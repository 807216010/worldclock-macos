// WorldClock.m — v1.0.4
//
// WorldClock is a lightweight native macOS menu bar world clock with a
// zero-permission active-time hydration / break reminder.
// Written in Objective-C using AppKit, IOKit, CoreGraphics and QuartzCore.
// Licensed under the MIT License (see LICENSE).
//
// Features:
//   - Menu bar clock: pinned cities, custom cities, 12/24h format, dates,
//     seconds, launch at login, single-instance guard and --self-test.
//   - Health reminder (v1.0.4) counts strictly active usage time:
//       * A pure HealthActivityTracker accumulates ONLY active-usage seconds
//         sampled every 30s while the display is awake and the session is
//         unlocked.
//       * System sleep / screen sleep / screen lock record an inactive
//         timestamp and stop sampling immediately (zero wakeups while asleep).
//       * Active iff awake, unlocked and (HID idle < 300s or a
//         PreventUserIdleDisplaySleep assertion > 0), so full-screen video
//         playback still counts as active usage.
//       * 5 minutes without input pause counting; 15 minutes away resets the
//         accumulated session and cancels snooze.
//       * All signals are zero-permission (NSWorkspace and distributed lock/
//         unlock notifications, CGSessionCopyCurrentDictionary fallback,
//         IOHIDSystem.HIDIdleTime, IOPMCopyAssertionsStatus). No TCC usage
//         descriptions or entitlements are required.
//       * "稍后 5 分钟" snoozes for 5 minutes of active usage; the status row
//         shows "本次已活跃 X 分钟 · 距下次提醒约 Y 分钟".
//   - Animated frosted-glass reminder card and a pure-code vector
//     AppIcon.icns icon.

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <mach/mach_time.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <CoreGraphics/CoreGraphics.h>

#pragma mark - Constants

static NSString *const kWorldClockBundleIdentifier = @"com.xuanjing.worldclock";
static const CGFloat kCardWidth = 380.0;
static const CGFloat kCardHeight = 200.0;
static const NSInteger kHealthSnoozeMinutes = 5; // v1.0.2 UI: "稍后 5 分钟"
static const NSTimeInterval kHealthSampleInterval = 30.0;   // light sample every 30s while display is on
static const NSTimeInterval kHealthIdlePauseSeconds = 300.0; // pause after 5 min without input
static const NSTimeInterval kHealthAwayResetSeconds = 900.0; // >= 15 min inactive resets the session
static const NSTimeInterval kHealthMaxTickDt = 75.0;         // defensive upper clamp for one tick
static const NSTimeInterval kHealthSnoozeActiveSeconds = (NSTimeInterval)kHealthSnoozeMinutes * 60.0;

#pragma mark - Small helpers

// Monotonic clock that keeps counting across system sleep, so away/sleep spans
// are measured correctly without ever using wall-clock time for accumulation.
static double WCMonotonicSeconds(void) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_timebase_info(&timebase);
    });
    uint64_t ticks = mach_continuous_time();
    if (timebase.denom == 0) return 0.0;
    return (double)ticks * (double)timebase.numer / (double)timebase.denom / 1e9;
}

// Zero-permission screen-lock check (fallback for missed distributed notifications).
static BOOL WCIsScreenLocked(void) {
    BOOL locked = NO;
    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    if (session) {
        CFTypeRef value = CFDictionaryGetValue(session, CFSTR("CGSSessionScreenIsLocked"));
        if (value && CFGetTypeID(value) == CFBooleanGetTypeID()) {
            locked = CFBooleanGetValue((CFBooleanRef)value);
        }
        CFRelease(session);
    }
    return locked;
}

// Zero-permission HID idle time: IOHIDSystem.HIDIdleTime (nanoseconds).
static BOOL WCReadHIDIdleSeconds(double *outSeconds) {
    if (!outSeconds) return NO;
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"));
    if (service == IO_OBJECT_NULL) return NO;
    BOOL ok = NO;
    CFTypeRef property = IORegistryEntryCreateCFProperty(service, CFSTR("HIDIdleTime"), kCFAllocatorDefault, 0);
    if (property) {
        if (CFGetTypeID(property) == CFNumberGetTypeID()) {
            int64_t nanoseconds = 0;
            if (CFNumberGetValue((CFNumberRef)property, kCFNumberSInt64Type, &nanoseconds)) {
                *outSeconds = (double)nanoseconds / 1e9;
                ok = YES;
            }
        }
        CFRelease(property);
    }
    IOObjectRelease(service);
    return ok;
}

// Fallback idle source when IOHIDSystem cannot be read.
static BOOL WCCGEventIdleSeconds(double *outSeconds) {
    if (!outSeconds) return NO;
    CFTimeInterval idle = CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateCombinedSessionState,
                                                                 kCGAnyInputEventType);
    if (!isfinite(idle) || idle < 0.0) return NO;
    *outSeconds = (double)idle;
    return YES;
}

// Only PreventUserIdleDisplaySleep is consulted: PreventUserIdleSystemSleep is
// held by sharingd/powerd for long stretches and must never mark a user active.
static BOOL WCHasDisplaySleepAssertion(void) {
    CFDictionaryRef assertions = NULL;
    IOReturn status = IOPMCopyAssertionsStatus(&assertions);
    if (status != kIOReturnSuccess || !assertions) return NO;
    BOOL active = NO;
    CFTypeRef value = CFDictionaryGetValue(assertions, CFSTR("PreventUserIdleDisplaySleep"));
    if (value) {
        if (CFGetTypeID(value) == CFNumberGetTypeID()) {
            long long count = 0;
            if (CFNumberGetValue((CFNumberRef)value, kCFNumberLongLongType, &count)) {
                active = count > 0;
            }
        } else if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
            active = CFBooleanGetValue((CFBooleanRef)value);
        }
    }
    CFRelease(assertions);
    return active;
}

static BOOL WCIsDarkAppearance(NSAppearance *appearance) {
    if (!appearance) return NO;
    NSAppearanceName name = [appearance bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
    return [name isEqualToString:NSAppearanceNameDarkAqua];
}

// Resolve a (possibly dynamic) NSColor under a specific appearance so its
// CGColor does not depend on the thread/current appearance at call time.
static NSColor *WCResolvedColor(NSColor *color, NSAppearance *appearance) {
    if (!color) return nil;
    __block NSColor *resolved = color;
    if (appearance) {
        [appearance performAsCurrentDrawingAppearance:^{
            resolved = [color colorUsingColorSpace:NSColorSpace.sRGBColorSpace] ?: color;
        }];
    }
    return resolved;
}

#pragma mark - CityZone

@interface CityZone : NSObject
@property (nonatomic, copy) NSString *cityId;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *shortLabel;
@property (nonatomic, copy) NSString *englishLabel;
@property (nonatomic, copy) NSString *timeZoneId;
@property (nonatomic, assign) BOOL isCustom;

- (instancetype)initWithId:(NSString *)cityId
                      name:(NSString *)name
                shortLabel:(NSString *)shortLabel
              englishLabel:(NSString *)englishLabel
                timeZoneId:(NSString *)timeZoneId
                  isCustom:(BOOL)isCustom;
- (NSString *)displayLabelUsingEnglish:(BOOL)useEnglish;
- (NSTimeZone *)timeZone;
- (NSDictionary *)toDictionary;
+ (CityZone *)fromDictionary:(NSDictionary *)dict;
+ (NSArray<CityZone *> *)builtInCities;
+ (NSArray<NSString *> *)defaultPinnedIds;
@end

@implementation CityZone

- (instancetype)initWithId:(NSString *)cityId
                      name:(NSString *)name
                shortLabel:(NSString *)shortLabel
              englishLabel:(NSString *)englishLabel
                timeZoneId:(NSString *)timeZoneId
                  isCustom:(BOOL)isCustom {
    self = [super init];
    if (self) {
        _cityId = [cityId copy];
        _name = [name copy];
        _shortLabel = [shortLabel copy];
        _englishLabel = [englishLabel copy];
        _timeZoneId = [timeZoneId copy];
        _isCustom = isCustom;
    }
    return self;
}

- (NSString *)displayLabelUsingEnglish:(BOOL)useEnglish {
    if (useEnglish && !self.isCustom && self.englishLabel.length > 0) {
        return self.englishLabel;
    }
    if (self.shortLabel.length > 0) return self.shortLabel;
    if (self.name.length > 0) return self.name;
    return self.timeZoneId ?: @"";
}

- (NSTimeZone *)timeZone {
    if (self.timeZoneId.length == 0) return nil;
    return [NSTimeZone timeZoneWithName:self.timeZoneId];
}

- (NSDictionary *)toDictionary {
    return @{
        @"id": self.cityId ?: @"",
        @"name": self.name ?: @"",
        @"shortLabel": self.shortLabel ?: @"",
        @"englishLabel": self.englishLabel ?: @"",
        @"timeZoneId": self.timeZoneId ?: @"",
        @"isCustom": @(self.isCustom)
    };
}

+ (CityZone *)fromDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    NSString *cityId = dict[@"id"];
    NSString *name = dict[@"name"];
    NSString *timeZoneId = dict[@"timeZoneId"];
    if (![cityId isKindOfClass:[NSString class]] || cityId.length == 0) return nil;
    if (![name isKindOfClass:[NSString class]] || name.length == 0) return nil;
    if (![timeZoneId isKindOfClass:[NSString class]] || timeZoneId.length == 0) return nil;
    NSString *shortLabel = [dict[@"shortLabel"] isKindOfClass:[NSString class]] ? dict[@"shortLabel"] : name;
    NSString *englishLabel = [dict[@"englishLabel"] isKindOfClass:[NSString class]] ? dict[@"englishLabel"] : shortLabel;
    BOOL custom = [dict[@"isCustom"] isKindOfClass:[NSNumber class]] ? [dict[@"isCustom"] boolValue] : YES;
    return [[CityZone alloc] initWithId:cityId
                                    name:name
                              shortLabel:shortLabel
                            englishLabel:englishLabel
                              timeZoneId:timeZoneId
                                isCustom:custom];
}

+ (NSArray<CityZone *> *)builtInCities {
    static NSArray<CityZone *> *cities = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cities = @[
            [[CityZone alloc] initWithId:@"Asia/Shanghai" name:@"北京" shortLabel:@"京" englishLabel:@"BJ" timeZoneId:@"Asia/Shanghai" isCustom:NO],
            [[CityZone alloc] initWithId:@"America/Chicago" name:@"芝加哥" shortLabel:@"芝" englishLabel:@"CHI" timeZoneId:@"America/Chicago" isCustom:NO],
            [[CityZone alloc] initWithId:@"Australia/Sydney" name:@"悉尼" shortLabel:@"悉" englishLabel:@"SYD" timeZoneId:@"Australia/Sydney" isCustom:NO],
            [[CityZone alloc] initWithId:@"Asia/Tokyo" name:@"东京" shortLabel:@"东" englishLabel:@"TYO" timeZoneId:@"Asia/Tokyo" isCustom:NO],
            [[CityZone alloc] initWithId:@"America/New_York" name:@"纽约" shortLabel:@"纽" englishLabel:@"NYC" timeZoneId:@"America/New_York" isCustom:NO],
            [[CityZone alloc] initWithId:@"Europe/London" name:@"伦敦" shortLabel:@"伦" englishLabel:@"LON" timeZoneId:@"Europe/London" isCustom:NO],
            [[CityZone alloc] initWithId:@"America/Los_Angeles" name:@"洛杉矶" shortLabel:@"洛" englishLabel:@"LAX" timeZoneId:@"America/Los_Angeles" isCustom:NO],
            [[CityZone alloc] initWithId:@"Asia/Singapore" name:@"新加坡" shortLabel:@"新" englishLabel:@"SGP" timeZoneId:@"Asia/Singapore" isCustom:NO]
        ];
    });
    return cities;
}

+ (NSArray<NSString *> *)defaultPinnedIds {
    return @[ @"Asia/Shanghai" ];
}

@end

#pragma mark - HealthReminderScheduler

@interface HealthReminderScheduler : NSObject
+ (BOOL)isValidIntervalMinutes:(NSInteger)minutes;
+ (NSDate *)nextFireDateFrom:(NSDate *)date intervalMinutes:(NSInteger)minutes;
+ (NSDate *)snoozeFireDateFrom:(NSDate *)date;
+ (NSInteger)remainingMinutesUntil:(NSDate *)date from:(NSDate *)now;
+ (BOOL)shouldTriggerOnTickAt:(NSDate *)now
                 nextFireDate:(NSDate *)nextFireDate
                      enabled:(BOOL)enabled
                 popupVisible:(BOOL)popupVisible;
+ (NSDate *)resolvedNextFireDateAfterWakeAt:(NSDate *)now
                               nextFireDate:(NSDate *)nextFireDate
                            intervalMinutes:(NSInteger)minutes
                                    enabled:(BOOL)enabled
                               popupVisible:(BOOL)popupVisible
                              shouldShowOnce:(BOOL *)shouldShowOnce;
@end

@implementation HealthReminderScheduler

+ (BOOL)isValidIntervalMinutes:(NSInteger)minutes {
    return minutes >= 1 && minutes <= 360;
}

+ (NSDate *)nextFireDateFrom:(NSDate *)date intervalMinutes:(NSInteger)minutes {
    if (!date) date = [NSDate date];
    NSInteger validMinutes = [self isValidIntervalMinutes:minutes] ? minutes : 45;
    return [date dateByAddingTimeInterval:(NSTimeInterval)validMinutes * 60.0];
}

+ (NSDate *)snoozeFireDateFrom:(NSDate *)date {
    if (!date) date = [NSDate date];
    return [date dateByAddingTimeInterval:(NSTimeInterval)kHealthSnoozeMinutes * 60.0];
}

+ (NSInteger)remainingMinutesUntil:(NSDate *)date from:(NSDate *)now {
    if (!date || !now) return 0;
    NSTimeInterval delta = [date timeIntervalSinceDate:now];
    if (delta <= 0) return 0;
    return (NSInteger)ceil(delta / 60.0);
}

+ (BOOL)shouldTriggerOnTickAt:(NSDate *)now
                 nextFireDate:(NSDate *)nextFireDate
                      enabled:(BOOL)enabled
                 popupVisible:(BOOL)popupVisible {
    if (!nextFireDate) return NO;
    if (popupVisible) return NO;
    if (!enabled) return NO;
    if (!now) now = [NSDate date];
    return [now timeIntervalSinceDate:nextFireDate] >= 0.0;
}

+ (NSDate *)resolvedNextFireDateAfterWakeAt:(NSDate *)now
                               nextFireDate:(NSDate *)nextFireDate
                            intervalMinutes:(NSInteger)minutes
                                    enabled:(BOOL)enabled
                               popupVisible:(BOOL)popupVisible
                              shouldShowOnce:(BOOL *)shouldShowOnce {
    if (!now) now = [NSDate date];
    if (shouldShowOnce) *shouldShowOnce = NO;
    if (enabled && nextFireDate) {
        NSTimeInterval overdue = [now timeIntervalSinceDate:nextFireDate];
        if (overdue < 0.0) {
            // Fire time is still in the future: keep it.
            return nextFireDate;
        }
        // Missed by <= 15 minutes: show once immediately after wake unless the
        // popup is already on screen or it would duplicate a pending popup.
        if (overdue <= 900.0 && !popupVisible) {
            if (shouldShowOnce) *shouldShowOnce = YES;
        }
    }
    return [self nextFireDateFrom:now intervalMinutes:minutes];
}

@end

#pragma mark - HealthActivityTracker (v1.0.4 active-usage state machine)

typedef struct {
    BOOL shouldFire;
    BOOL resetByAway;
    BOOL accumulatedThisTick;
    double dt;
    double accumulatedActiveSec;
} HealthTickResult;

// Pure, deterministic state machine: every method takes explicit monotonic
// seconds so --self-test can exercise sleep/wake/lock/away/snooze scenarios
// without touching the real system power state.
@interface HealthActivityTracker : NSObject
@property (nonatomic, assign, readonly) double accumulatedActiveSec;
@property (nonatomic, assign, readonly) BOOL hasSnooze;
@property (nonatomic, assign, readonly) BOOL awaitingResponse;
@property (nonatomic, assign, readonly) BOOL hasInactiveSince;
@property (nonatomic, assign, readonly) double inactiveSinceSec;

+ (BOOL)isActiveWithSystemAsleep:(BOOL)systemAsleep
                    screensAsleep:(BOOL)screensAsleep
                     screenLocked:(BOOL)screenLocked
                      idleSeconds:(double)idleSeconds
                     ioKitIdleOK:(BOOL)ioKitIdleOK
                displayAssertion:(BOOL)displayAssertion;
- (void)resetAccumulation;
- (void)noteSnooze;
- (void)noteInactiveAtSec:(double)nowSec;
- (BOOL)noteActiveAtSec:(double)nowSec;
- (double)targetActiveSecondsForIntervalMinutes:(NSInteger)intervalMinutes;
- (double)remainingActiveSecondsForIntervalMinutes:(NSInteger)intervalMinutes;
- (HealthTickResult)recordTickAtSec:(double)nowSec
                              active:(BOOL)active
                             enabled:(BOOL)enabled
                     intervalMinutes:(NSInteger)intervalMinutes
                        popupVisible:(BOOL)popupVisible;
@end

@implementation HealthActivityTracker {
    double _accumulatedActiveSec;
    BOOL _hasSnooze;
    double _snoozeTargetActiveSec;
    BOOL _awaitingResponse;
    BOOL _hasInactiveSince;
    double _inactiveSinceSec;
    BOOL _hasLastSample;
    double _lastSampleSec;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self resetAccumulation];
        _hasInactiveSince = NO;
        _inactiveSinceSec = 0.0;
        _hasLastSample = NO;
        _lastSampleSec = 0.0;
    }
    return self;
}

+ (BOOL)isActiveWithSystemAsleep:(BOOL)systemAsleep
                    screensAsleep:(BOOL)screensAsleep
                     screenLocked:(BOOL)screenLocked
                      idleSeconds:(double)idleSeconds
                     ioKitIdleOK:(BOOL)ioKitIdleOK
                displayAssertion:(BOOL)displayAssertion {
    if (systemAsleep || screensAsleep || screenLocked) return NO;
    if (displayAssertion) return YES;
    // Conservative: if idle time cannot be read and there is no display
    // assertion, pause accumulation instead of guessing.
    if (!ioKitIdleOK) return NO;
    return idleSeconds < kHealthIdlePauseSeconds;
}

- (double)accumulatedActiveSec { return _accumulatedActiveSec; }
- (BOOL)hasSnooze { return _hasSnooze; }
- (BOOL)awaitingResponse { return _awaitingResponse; }
- (BOOL)hasInactiveSince { return _hasInactiveSince; }
- (double)inactiveSinceSec { return _inactiveSinceSec; }

- (void)resetAccumulation {
    _accumulatedActiveSec = 0.0;
    _hasSnooze = NO;
    _snoozeTargetActiveSec = 0.0;
    _awaitingResponse = NO;
}

- (void)noteSnooze {
    _hasSnooze = YES;
    _snoozeTargetActiveSec = _accumulatedActiveSec + kHealthSnoozeActiveSeconds;
    _awaitingResponse = NO;
}

- (double)targetActiveSecondsForIntervalMinutes:(NSInteger)intervalMinutes {
    if (_hasSnooze) return _snoozeTargetActiveSec;
    NSInteger valid = [HealthReminderScheduler isValidIntervalMinutes:intervalMinutes] ? intervalMinutes : 45;
    return (double)valid * 60.0;
}

- (double)remainingActiveSecondsForIntervalMinutes:(NSInteger)intervalMinutes {
    double remaining = [self targetActiveSecondsForIntervalMinutes:intervalMinutes] - _accumulatedActiveSec;
    return remaining > 0.0 ? remaining : 0.0;
}

- (void)noteInactiveAtSec:(double)nowSec {
    if (!_hasInactiveSince) {
        _hasInactiveSince = YES;
        _inactiveSinceSec = nowSec;
    }
    // Drop the dt baseline: the first sample after resuming starts fresh so a
    // sleep span can never leak into active time.
    _hasLastSample = NO;
}

- (BOOL)noteActiveAtSec:(double)nowSec {
    BOOL resetByAway = NO;
    if (_hasInactiveSince) {
        double away = nowSec - _inactiveSinceSec;
        _hasInactiveSince = NO;
        if (away >= kHealthAwayResetSeconds) {
            [self resetAccumulation];
            resetByAway = YES;
        }
    }
    _lastSampleSec = nowSec;
    _hasLastSample = YES;
    return resetByAway;
}

- (HealthTickResult)recordTickAtSec:(double)nowSec
                              active:(BOOL)active
                             enabled:(BOOL)enabled
                     intervalMinutes:(NSInteger)intervalMinutes
                        popupVisible:(BOOL)popupVisible {
    HealthTickResult result;
    memset(&result, 0, sizeof(result));

    double dt = 0.0;
    if (_hasLastSample) {
        double rawDt = nowSec - _lastSampleSec;
        if (rawDt > kHealthMaxTickDt) {
            // Defensive: a jump larger than one sample interval means a sleep
            // or clock slip bypassed our notifications; never credit it.
            dt = 0.0;
            if (!_hasInactiveSince) {
                _hasInactiveSince = YES;
                _inactiveSinceSec = _lastSampleSec;
            }
        } else if (rawDt > 0.0) {
            dt = rawDt;
        }
    }
    _lastSampleSec = nowSec;
    _hasLastSample = YES;

    if (!enabled) {
        result.accumulatedActiveSec = _accumulatedActiveSec;
        return result;
    }

    if (!active) {
        if (!_hasInactiveSince) {
            _hasInactiveSince = YES;
            _inactiveSinceSec = nowSec;
        }
        double away = nowSec - _inactiveSinceSec;
        if (away >= kHealthAwayResetSeconds &&
            (_accumulatedActiveSec > 0.0 || _hasSnooze || _awaitingResponse)) {
            [self resetAccumulation];
            result.resetByAway = YES;
        }
        result.accumulatedActiveSec = _accumulatedActiveSec;
        return result;
    }

    if (_hasInactiveSince) {
        double away = nowSec - _inactiveSinceSec;
        _hasInactiveSince = NO;
        if (away >= kHealthAwayResetSeconds) {
            [self resetAccumulation];
            result.resetByAway = YES;
        }
    }

    double countedDt = dt > kHealthMaxTickDt ? kHealthMaxTickDt : dt;
    _accumulatedActiveSec += countedDt;
    result.dt = countedDt;
    result.accumulatedThisTick = countedDt > 0.0;
    result.accumulatedActiveSec = _accumulatedActiveSec;

    double target = [self targetActiveSecondsForIntervalMinutes:intervalMinutes];
    if (!_awaitingResponse && !popupVisible && _accumulatedActiveSec >= target) {
        _awaitingResponse = YES;
        result.shouldFire = YES;
    }
    return result;
}

@end

#pragma mark - ClockFormatter

@interface ClockFormatter : NSObject
+ (NSString *)formattedTimeForDate:(NSDate *)date
                        inTimeZone:(NSTimeZone *)timeZone
                         use24Hour:(BOOL)use24Hour
                        showSeconds:(BOOL)showSeconds;
+ (NSString *)utcOffsetStringForDate:(NSDate *)date inTimeZone:(NSTimeZone *)timeZone;
+ (NSString *)formattedShortDateForDate:(NSDate *)date inTimeZone:(NSTimeZone *)timeZone;
+ (NSString *)formattedStatusBarSegmentForCity:(CityZone *)city
                                          date:(NSDate *)date
                                     use24Hour:(BOOL)use24Hour
                                   showSeconds:(BOOL)showSeconds
                                      showDate:(BOOL)showDate
                                    useEnglish:(BOOL)useEnglish;
+ (NSString *)formattedDateAndWeekdayForDate:(NSDate *)date inTimeZone:(NSTimeZone *)timeZone;
+ (NSString *)formattedClipboardTextForCity:(CityZone *)city
                                       date:(NSDate *)date
                                  use24Hour:(BOOL)use24Hour
                                showSeconds:(BOOL)showSeconds;
+ (NSInteger)dayOffsetForDate:(NSDate *)date inTimeZone:(NSTimeZone *)timeZone relativeTo:(NSTimeZone *)referenceTimeZone;
+ (int)runSelfTest;
@end

@implementation ClockFormatter

+ (NSDateFormatter *)formatterWithTimeZone:(NSTimeZone *)timeZone format:(NSString *)format {
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    NSCalendar *cal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    fmt.calendar = cal;
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    if (timeZone) fmt.timeZone = timeZone;
    fmt.dateFormat = format;
    return fmt;
}

+ (NSString *)formattedTimeForDate:(NSDate *)date
                        inTimeZone:(NSTimeZone *)timeZone
                         use24Hour:(BOOL)use24Hour
                        showSeconds:(BOOL)showSeconds {
    if (!date || !timeZone) return @"";
    NSString *format;
    if (use24Hour) {
        format = showSeconds ? @"HH:mm:ss" : @"HH:mm";
    } else {
        format = showSeconds ? @"h:mm:ss a" : @"h:mm a";
    }
    NSDateFormatter *fmt = [self formatterWithTimeZone:timeZone format:format];
    return [fmt stringFromDate:date] ?: @"";
}

+ (NSString *)utcOffsetStringForDate:(NSDate *)date inTimeZone:(NSTimeZone *)timeZone {
    if (!date || !timeZone) return @"UTC";
    NSInteger seconds = [timeZone secondsFromGMTForDate:date];
    if (seconds == 0) return @"UTC";
    NSString *sign = seconds < 0 ? @"-" : @"+";
    NSInteger absSeconds = labs((long)seconds);
    NSInteger hours = absSeconds / 3600;
    NSInteger minutes = (absSeconds % 3600) / 60;
    if (minutes != 0) {
        return [NSString stringWithFormat:@"UTC%@%ld:%02ld", sign, (long)hours, (long)minutes];
    }
    return [NSString stringWithFormat:@"UTC%@%ld", sign, (long)hours];
}

+ (NSString *)formattedShortDateForDate:(NSDate *)date inTimeZone:(NSTimeZone *)timeZone {
    if (!date || !timeZone) return @"";
    NSCalendar *cal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    cal.timeZone = timeZone;
    NSDateComponents *c = [cal components:(NSCalendarUnitMonth | NSCalendarUnitDay) fromDate:date];
    return [NSString stringWithFormat:@"%02ld/%02ld", (long)c.month, (long)c.day];
}

+ (NSString *)formattedStatusBarSegmentForCity:(CityZone *)city
                                          date:(NSDate *)date
                                     use24Hour:(BOOL)use24Hour
                                   showSeconds:(BOOL)showSeconds
                                      showDate:(BOOL)showDate
                                    useEnglish:(BOOL)useEnglish {
    if (!city || !date) return @"";
    NSTimeZone *tz = [city timeZone];
    if (!tz) return [NSString stringWithFormat:@"%@ (无效时区)", city.name ?: @""];
    NSString *label = [city displayLabelUsingEnglish:useEnglish];
    NSString *time = [self formattedTimeForDate:date inTimeZone:tz use24Hour:use24Hour showSeconds:showSeconds];
    if (showDate) {
        NSString *shortDate = [self formattedShortDateForDate:date inTimeZone:tz];
        return [NSString stringWithFormat:@"%@ %@ %@", label, shortDate, time];
    }
    return [NSString stringWithFormat:@"%@ %@", label, time];
}

+ (NSString *)formattedDateAndWeekdayForDate:(NSDate *)date inTimeZone:(NSTimeZone *)timeZone {
    if (!date || !timeZone) return @"";
    static NSArray<NSString *> *weekdays = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        weekdays = @[ @"周日", @"周一", @"周二", @"周三", @"周四", @"周五", @"周六" ];
    });
    NSCalendar *cal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    cal.timeZone = timeZone;
    NSDateComponents *c = [cal components:(NSCalendarUnitMonth | NSCalendarUnitDay | NSCalendarUnitWeekday) fromDate:date];
    NSInteger idx = (NSInteger)c.weekday - 1;
    NSString *weekday = (idx >= 0 && idx < (NSInteger)weekdays.count) ? weekdays[(NSUInteger)idx] : @"";
    return [NSString stringWithFormat:@"%02ld/%02ld %@", (long)c.month, (long)c.day, weekday];
}

+ (NSString *)formattedClipboardTextForCity:(CityZone *)city
                                       date:(NSDate *)date
                                  use24Hour:(BOOL)use24Hour
                                showSeconds:(BOOL)showSeconds {
    if (!city || !date) return @"";
    NSTimeZone *tz = [city timeZone];
    if (!tz) return [NSString stringWithFormat:@"%@ (无效时区)", city.name ?: @""];
    NSDateFormatter *dateFmt = [self formatterWithTimeZone:tz format:@"yyyy-MM-dd"];
    NSString *dateString = [dateFmt stringFromDate:date] ?: @"";
    NSString *time = [self formattedTimeForDate:date inTimeZone:tz use24Hour:use24Hour showSeconds:showSeconds];
    NSString *offset = [self utcOffsetStringForDate:date inTimeZone:tz];
    return [NSString stringWithFormat:@"%@ %@ %@ (%@)", city.name ?: @"", dateString, time, offset];
}

+ (NSInteger)dayOffsetForDate:(NSDate *)date inTimeZone:(NSTimeZone *)timeZone relativeTo:(NSTimeZone *)referenceTimeZone {
    if (!date || !timeZone || !referenceTimeZone) return 0;
    NSCalendar *refCal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    refCal.timeZone = referenceTimeZone;
    NSCalendar *cityCal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    cityCal.timeZone = timeZone;
    NSUInteger units = NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay;
    NSDateComponents *refComps = [refCal components:units fromDate:date];
    NSDateComponents *cityComps = [cityCal components:units fromDate:date];
    NSCalendar *utcCal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    utcCal.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    NSDate *refDay = [utcCal dateFromComponents:refComps];
    NSDate *cityDay = [utcCal dateFromComponents:cityComps];
    if (!refDay || !cityDay) return 0;
    NSDateComponents *diff = [utcCal components:NSCalendarUnitDay fromDate:refDay toDate:cityDay options:0];
    return diff.day;
}

+ (int)runSelfTest {
    BOOL ok = YES;
    NSTimeZone *chi = [NSTimeZone timeZoneWithName:@"America/Chicago"];
    NSTimeZone *bj = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
    NSTimeZone *syd = [NSTimeZone timeZoneWithName:@"Australia/Sydney"];
    NSTimeZone *lon = [NSTimeZone timeZoneWithName:@"Europe/London"];
    NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
    NSDate *winterSame = [iso dateFromString:@"2026-12-20T12:11:00Z"];
    NSDate *winterCross = [iso dateFromString:@"2026-12-20T18:00:00Z"];
    NSDate *summerDst = [iso dateFromString:@"2026-07-15T17:00:00Z"];

    NSArray *cases = @[
        @{ @"label": @"Winter same-day", @"date": winterSame ?: [NSDate date] },
        @{ @"label": @"Winter cross-day", @"date": winterCross ?: [NSDate date] },
        @{ @"label": @"Summer DST", @"date": summerDst ?: [NSDate date] }
    ];
    for (NSDictionary *c in cases) {
        NSString *label = c[@"label"];
        NSDate *date = c[@"date"];
        const char *chiStr = [[self formattedTimeForDate:date inTimeZone:chi use24Hour:YES showSeconds:NO] UTF8String];
        const char *chiOff = [[self utcOffsetStringForDate:date inTimeZone:chi] UTF8String];
        const char *bjStr = [[self formattedTimeForDate:date inTimeZone:bj use24Hour:YES showSeconds:NO] UTF8String];
        const char *bjOff = [[self utcOffsetStringForDate:date inTimeZone:bj] UTF8String];
        long crossDiff = (long)[self dayOffsetForDate:date inTimeZone:bj relativeTo:chi];
        const char *sydStr = [[self formattedTimeForDate:date inTimeZone:syd use24Hour:YES showSeconds:NO] UTF8String];
        long sydDiff = (long)[self dayOffsetForDate:date inTimeZone:syd relativeTo:chi];
        const char *lonStr = [[self formattedTimeForDate:date inTimeZone:lon use24Hour:YES showSeconds:NO] UTF8String];
        const char *lonOff = [[self utcOffsetStringForDate:date inTimeZone:lon] UTF8String];
        fprintf(stdout, "[%s] Chi=%s(%s) | BJ=%s(%s, diff=%ldd) | Syd=%s(diff=%ldd) | Lon=%s(%s)\n",
                [label UTF8String], chiStr, chiOff, bjStr, bjOff, crossDiff, sydStr, sydDiff, lonStr, lonOff);
    }

    if (![[self utcOffsetStringForDate:winterSame inTimeZone:chi] isEqualToString:@"UTC-6"]) ok = NO;
    if (![[self utcOffsetStringForDate:winterSame inTimeZone:bj] isEqualToString:@"UTC+8"]) ok = NO;
    if ([self dayOffsetForDate:winterSame inTimeZone:bj relativeTo:chi] != 0) ok = NO;
    if ([self dayOffsetForDate:winterCross inTimeZone:bj relativeTo:chi] != 1) ok = NO;
    if (![[self utcOffsetStringForDate:summerDst inTimeZone:chi] isEqualToString:@"UTC-5"]) ok = NO;
    if ([self dayOffsetForDate:summerDst inTimeZone:chi relativeTo:chi] != 0) ok = NO;
    if (![[self utcOffsetStringForDate:summerDst inTimeZone:lon] isEqualToString:@"UTC+1"]) ok = NO;
    if ([self dayOffsetForDate:summerDst inTimeZone:syd relativeTo:chi] != 1) ok = NO;
    if ([self dayOffsetForDate:summerDst inTimeZone:lon relativeTo:chi] != 0) ok = NO;

    NSArray<CityZone *> *cities = [CityZone builtInCities];
    CityZone *beijing = cities[0];
    CityZone *chicago = cities[1];
    NSString *seg1 = [self formattedStatusBarSegmentForCity:beijing date:winterSame use24Hour:YES showSeconds:NO showDate:YES useEnglish:YES];
    NSString *seg2 = [self formattedStatusBarSegmentForCity:chicago date:winterSame use24Hour:YES showSeconds:NO showDate:YES useEnglish:YES];
    NSString *seg3 = [self formattedStatusBarSegmentForCity:beijing date:winterCross use24Hour:YES showSeconds:NO showDate:YES useEnglish:YES];
    NSString *seg4 = [self formattedStatusBarSegmentForCity:chicago date:winterCross use24Hour:YES showSeconds:NO showDate:YES useEnglish:YES];
    NSString *seg5 = [self formattedStatusBarSegmentForCity:beijing date:winterCross use24Hour:YES showSeconds:NO showDate:NO useEnglish:YES];
    NSString *seg6 = [self formattedStatusBarSegmentForCity:beijing date:winterCross use24Hour:YES showSeconds:NO showDate:YES useEnglish:NO];
    NSString *seg5b = [self formattedStatusBarSegmentForCity:chicago date:winterCross use24Hour:YES showSeconds:NO showDate:NO useEnglish:YES];
    NSString *seg6b = [self formattedStatusBarSegmentForCity:chicago date:winterCross use24Hour:YES showSeconds:NO showDate:YES useEnglish:NO];
    fprintf(stdout, "[StatusBar same-day]  %s  %s\n", [seg1 UTF8String], [seg2 UTF8String]);
    fprintf(stdout, "[StatusBar cross-day] %s  %s\n", [seg3 UTF8String], [seg4 UTF8String]);
    fprintf(stdout, "[StatusBar compact]   %s  %s\n", [seg5 UTF8String], [seg5b UTF8String]);
    fprintf(stdout, "[StatusBar chinese]   %s  %s\n", [seg6 UTF8String], [seg6b UTF8String]);
    if (![seg1 isEqualToString:@"BJ 12/20 20:11"]) ok = NO;
    if (![seg2 isEqualToString:@"CHI 12/20 06:11"]) ok = NO;
    if (![seg3 isEqualToString:@"BJ 12/21 02:00"]) ok = NO;
    if (![seg4 isEqualToString:@"CHI 12/20 12:00"]) ok = NO;
    if (![seg5 isEqualToString:@"BJ 02:00"]) ok = NO;
    if (![seg5b isEqualToString:@"CHI 12:00"]) ok = NO;
    if (![seg6 isEqualToString:@"京 12/21 02:00"]) ok = NO;
    if (![seg6b isEqualToString:@"芝 12/20 12:00"]) ok = NO;

    CityZone *custom = [[CityZone alloc] initWithId:@"custom:test" name:@"巴黎" shortLabel:@"巴" englishLabel:@"巴" timeZoneId:@"Europe/Paris" isCustom:YES];
    if (![[custom displayLabelUsingEnglish:YES] isEqualToString:@"巴"]) ok = NO;
    if (![[custom displayLabelUsingEnglish:NO] isEqualToString:@"巴"]) ok = NO;

    if (![HealthReminderScheduler isValidIntervalMinutes:1]) ok = NO;
    if (![HealthReminderScheduler isValidIntervalMinutes:45]) ok = NO;
    if (![HealthReminderScheduler isValidIntervalMinutes:360]) ok = NO;
    if ([HealthReminderScheduler isValidIntervalMinutes:0]) ok = NO;
    if ([HealthReminderScheduler isValidIntervalMinutes:-10]) ok = NO;
    if ([HealthReminderScheduler isValidIntervalMinutes:361]) ok = NO;

    NSDate *base = [iso dateFromString:@"2026-12-20T12:00:00Z"];
    if (!base) base = [NSDate date];
    NSDate *next = [HealthReminderScheduler nextFireDateFrom:base intervalMinutes:45];
    if (fabs([next timeIntervalSinceDate:base] - 45.0 * 60.0) > 0.01) ok = NO;
    if ([HealthReminderScheduler remainingMinutesUntil:next from:base] != 45) ok = NO;
    NSDate *soon = [base dateByAddingTimeInterval:30.0];
    if ([HealthReminderScheduler remainingMinutesUntil:next from:soon] != 45) ok = NO;
    NSDate *past = [base dateByAddingTimeInterval:45.0 * 60.0 + 1.0];
    if ([HealthReminderScheduler remainingMinutesUntil:next from:past] != 0) ok = NO;
    NSDate *snooze = [HealthReminderScheduler snoozeFireDateFrom:base];
    if (fabs([snooze timeIntervalSinceDate:base] - (NSTimeInterval)kHealthSnoozeMinutes * 60.0) > 0.01) ok = NO;
    if (![HealthReminderScheduler shouldTriggerOnTickAt:base nextFireDate:next enabled:YES popupVisible:NO]) {}
    if ([HealthReminderScheduler shouldTriggerOnTickAt:base nextFireDate:next enabled:YES popupVisible:NO]) ok = NO;
    if ([HealthReminderScheduler shouldTriggerOnTickAt:next nextFireDate:next enabled:YES popupVisible:NO] == NO) ok = NO;
    if ([HealthReminderScheduler shouldTriggerOnTickAt:next nextFireDate:next enabled:NO popupVisible:NO]) ok = NO;
    if ([HealthReminderScheduler shouldTriggerOnTickAt:next nextFireDate:next enabled:YES popupVisible:YES]) ok = NO;

    BOOL showOnce = NO;
    NSDate *wakeNow = [next dateByAddingTimeInterval:10.0 * 60.0]; // 10 min overdue
    NSDate *resolved = [HealthReminderScheduler resolvedNextFireDateAfterWakeAt:wakeNow nextFireDate:next intervalMinutes:45 enabled:YES popupVisible:NO shouldShowOnce:&showOnce];
    if (!showOnce) ok = NO;
    if (fabs([resolved timeIntervalSinceDate:[wakeNow dateByAddingTimeInterval:45.0 * 60.0]]) > 0.01) ok = NO;
    BOOL showOnce2 = NO;
    NSDate *wakeTooLate = [next dateByAddingTimeInterval:20.0 * 60.0]; // >15 min overdue
    [HealthReminderScheduler resolvedNextFireDateAfterWakeAt:wakeTooLate nextFireDate:next intervalMinutes:45 enabled:YES popupVisible:NO shouldShowOnce:&showOnce2];
    if (showOnce2) ok = NO;
    BOOL showOnce3 = NO;
    NSDate *wakeEarly = [next dateByAddingTimeInterval:-5.0 * 60.0];
    NSDate *resolvedEarly = [HealthReminderScheduler resolvedNextFireDateAfterWakeAt:wakeEarly nextFireDate:next intervalMinutes:45 enabled:YES popupVisible:NO shouldShowOnce:&showOnce3];
    if (showOnce3) ok = NO;
    if (![resolvedEarly isEqualToDate:next]) ok = NO;

    // --- v1.0.4 active-usage tracker state machine (deterministic, no real sleep) ---
    HealthTickResult tr;

    // 1) Two 30s active ticks accumulate 60s.
    HealthActivityTracker *tracker = [[HealthActivityTracker alloc] init];
    [tracker noteActiveAtSec:1000.0];
    [tracker recordTickAtSec:1030.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO];
    tr = [tracker recordTickAtSec:1060.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO];
    if (fabs(tracker.accumulatedActiveSec - 60.0) > 0.01) ok = NO;
    if (tr.shouldFire) ok = NO;

    // 2) 5 min idle (idle >= 300s) pauses accumulation unless a display assertion exists.
    HealthActivityTracker *idleTracker = [[HealthActivityTracker alloc] init];
    [idleTracker noteActiveAtSec:0.0];
    [idleTracker recordTickAtSec:30.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO];
    double beforeIdle = idleTracker.accumulatedActiveSec;
    for (int i = 1; i <= 9; i++) {
        [idleTracker recordTickAtSec:30.0 + i * 30.0 active:NO enabled:YES intervalMinutes:45 popupVisible:NO];
    }
    if (fabs(beforeIdle - 30.0) > 0.01) ok = NO;
    if (fabs(idleTracker.accumulatedActiveSec - beforeIdle) > 0.01) ok = NO;
    if ([HealthActivityTracker isActiveWithSystemAsleep:NO screensAsleep:NO screenLocked:NO idleSeconds:299.0 ioKitIdleOK:YES displayAssertion:NO] == NO) ok = NO;
    if ([HealthActivityTracker isActiveWithSystemAsleep:NO screensAsleep:NO screenLocked:NO idleSeconds:300.0 ioKitIdleOK:YES displayAssertion:NO]) ok = NO;
    if ([HealthActivityTracker isActiveWithSystemAsleep:NO screensAsleep:NO screenLocked:NO idleSeconds:10.0 ioKitIdleOK:YES displayAssertion:NO] == NO) ok = NO;
    if ([HealthActivityTracker isActiveWithSystemAsleep:NO screensAsleep:NO screenLocked:NO idleSeconds:10.0 ioKitIdleOK:NO displayAssertion:NO]) ok = NO;
    if ([HealthActivityTracker isActiveWithSystemAsleep:NO screensAsleep:NO screenLocked:YES idleSeconds:10.0 ioKitIdleOK:YES displayAssertion:YES]) ok = NO;
    if ([HealthActivityTracker isActiveWithSystemAsleep:YES screensAsleep:NO screenLocked:NO idleSeconds:10.0 ioKitIdleOK:YES displayAssertion:YES]) ok = NO;
    if ([HealthActivityTracker isActiveWithSystemAsleep:NO screensAsleep:YES screenLocked:NO idleSeconds:10.0 ioKitIdleOK:YES displayAssertion:YES]) ok = NO;

    // 3) Short lock/sleep (< 15 min) preserves accumulated time and never fires on wake.
    HealthActivityTracker *shortTracker = [[HealthActivityTracker alloc] init];
    [shortTracker noteActiveAtSec:100.0];
    [shortTracker recordTickAtSec:130.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO];
    [shortTracker recordTickAtSec:160.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO];
    if (fabs(shortTracker.accumulatedActiveSec - 60.0) > 0.01) ok = NO;
    [shortTracker noteInactiveAtSec:170.0];
    BOOL resetShort = [shortTracker noteActiveAtSec:770.0]; // 10 min away
    if (resetShort) ok = NO;
    if (fabs(shortTracker.accumulatedActiveSec - 60.0) > 0.01) ok = NO;
    tr = [shortTracker recordTickAtSec:800.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO];
    if (tr.shouldFire) ok = NO;
    if (fabs(shortTracker.accumulatedActiveSec - 90.0) > 0.01) ok = NO;

    // 4) >= 15 min away (idle ticks) resets accumulation and never pops up.
    HealthActivityTracker *awayTracker = [[HealthActivityTracker alloc] init];
    [awayTracker noteActiveAtSec:0.0];
    for (int i = 1; i <= 20; i++) {
        [awayTracker recordTickAtSec:i * 30.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO];
    }
    if (fabs(awayTracker.accumulatedActiveSec - 600.0) > 0.01) ok = NO;
    HealthTickResult awayResult;
    for (int i = 21; i <= 51; i++) {
        awayResult = [awayTracker recordTickAtSec:i * 30.0 active:NO enabled:YES intervalMinutes:45 popupVisible:NO];
    }
    if (!awayResult.resetByAway) ok = NO;
    if (awayResult.shouldFire) ok = NO;
    if (fabs(awayTracker.accumulatedActiveSec) > 0.01) ok = NO;

    // 5) 8h sleep near the reminder threshold resets and NEVER pops on wake.
    HealthActivityTracker *sleepTracker = [[HealthActivityTracker alloc] init];
    [sleepTracker noteActiveAtSec:0.0];
    for (int i = 1; i <= 89; i++) {
        tr = [sleepTracker recordTickAtSec:i * 30.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO];
        if (tr.shouldFire) ok = NO;
    }
    if (fabs(sleepTracker.accumulatedActiveSec - 2670.0) > 0.01) ok = NO;
    [sleepTracker noteInactiveAtSec:2680.0];
    BOOL resetSleep = [sleepTracker noteActiveAtSec:2680.0 + 8.0 * 3600.0];
    if (!resetSleep) ok = NO;
    if (fabs(sleepTracker.accumulatedActiveSec) > 0.01) ok = NO;
    tr = [sleepTracker recordTickAtSec:2680.0 + 8.0 * 3600.0 + 30.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO];
    if (tr.shouldFire) ok = NO;
    if (fabs(sleepTracker.accumulatedActiveSec - 30.0) > 0.01) ok = NO;

    // 6) PreventUserIdleDisplaySleep keeps counting even when idle >= 300s.
    HealthActivityTracker *videoTracker = [[HealthActivityTracker alloc] init];
    [videoTracker noteActiveAtSec:0.0];
    BOOL videoActive = [HealthActivityTracker isActiveWithSystemAsleep:NO screensAsleep:NO screenLocked:NO idleSeconds:900.0 ioKitIdleOK:YES displayAssertion:YES];
    if (!videoActive) ok = NO;
    if ([HealthActivityTracker isActiveWithSystemAsleep:NO screensAsleep:NO screenLocked:NO idleSeconds:900.0 ioKitIdleOK:NO displayAssertion:YES] == NO) ok = NO;
    for (int i = 1; i <= 5; i++) {
        [videoTracker recordTickAtSec:i * 30.0 active:videoActive enabled:YES intervalMinutes:45 popupVisible:NO];
    }
    if (fabs(videoTracker.accumulatedActiveSec - 150.0) > 0.01) ok = NO;

    // 7) Active snooze = 5 min of active usage; away >= 15 min clears snooze.
    HealthActivityTracker *snoozeTracker = [[HealthActivityTracker alloc] init];
    [snoozeTracker noteActiveAtSec:0.0];
    [snoozeTracker recordTickAtSec:30.0 active:YES enabled:YES intervalMinutes:1 popupVisible:NO];
    HealthTickResult fireResult = [snoozeTracker recordTickAtSec:60.0 active:YES enabled:YES intervalMinutes:1 popupVisible:NO];
    if (!fireResult.shouldFire) ok = NO;
    if (!snoozeTracker.awaitingResponse) ok = NO;
    tr = [snoozeTracker recordTickAtSec:90.0 active:YES enabled:YES intervalMinutes:1 popupVisible:NO];
    if (tr.shouldFire) ok = NO;
    [snoozeTracker noteSnooze]; // target = 90 + 300 = 390
    for (int i = 4; i <= 12; i++) {
        tr = [snoozeTracker recordTickAtSec:i * 30.0 active:YES enabled:YES intervalMinutes:1 popupVisible:NO];
        if (tr.shouldFire) ok = NO;
    }
    tr = [snoozeTracker recordTickAtSec:390.0 active:YES enabled:YES intervalMinutes:1 popupVisible:NO];
    if (!tr.shouldFire) ok = NO;
    if (fabs(snoozeTracker.accumulatedActiveSec - 390.0) > 0.01) ok = NO;
    [snoozeTracker noteSnooze]; // target = 690
    [snoozeTracker noteInactiveAtSec:400.0];
    BOOL resetSnooze = [snoozeTracker noteActiveAtSec:1300.0]; // away 900s
    if (!resetSnooze) ok = NO;
    if (snoozeTracker.hasSnooze) ok = NO;
    if (snoozeTracker.awaitingResponse) ok = NO;
    if (fabs(snoozeTracker.accumulatedActiveSec) > 0.01) ok = NO;
    if (fabs([snoozeTracker remainingActiveSecondsForIntervalMinutes:45] - 2700.0) > 0.01) ok = NO;

    // 8) Manual reset clears accumulation, snooze and response state.
    [videoTracker resetAccumulation];
    if (fabs(videoTracker.accumulatedActiveSec) > 0.01 || videoTracker.hasSnooze || videoTracker.awaitingResponse) ok = NO;

    // 9) Defensive dt clamp: a >75s gap is never credited; a huge gap resets away time.
    HealthActivityTracker *gapTracker = [[HealthActivityTracker alloc] init];
    [gapTracker noteActiveAtSec:0.0];
    [gapTracker recordTickAtSec:30.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO];
    [gapTracker recordTickAtSec:106.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO]; // 76s gap -> ignored
    if (fabs(gapTracker.accumulatedActiveSec - 30.0) > 0.01) ok = NO;
    [gapTracker recordTickAtSec:1100.0 active:YES enabled:YES intervalMinutes:45 popupVisible:NO]; // >15 min gap -> reset
    if (fabs(gapTracker.accumulatedActiveSec) > 0.01) ok = NO;

    // 10) Disabled / popup-visible guard prevents firing.
    HealthActivityTracker *guardTracker = [[HealthActivityTracker alloc] init];
    [guardTracker noteActiveAtSec:0.0];
    tr = [guardTracker recordTickAtSec:60.0 active:YES enabled:NO intervalMinutes:1 popupVisible:NO];
    if (tr.shouldFire || guardTracker.accumulatedActiveSec > 0.01) ok = NO;
    [guardTracker noteActiveAtSec:100.0];
    [guardTracker recordTickAtSec:160.0 active:YES enabled:YES intervalMinutes:1 popupVisible:YES];
    tr = [guardTracker recordTickAtSec:190.0 active:YES enabled:YES intervalMinutes:1 popupVisible:YES];
    if (tr.shouldFire) ok = NO;

    fprintf(stdout, "[HealthActivity v1.0.4] sample=%.0fs idlePause=%.0fs awayReset=%.0fs maxTickDt=%.0fs snooze=%.0fs-active, state-machine=OK\n",
            kHealthSampleInterval, kHealthIdlePauseSeconds, kHealthAwayResetSeconds, kHealthMaxTickDt, kHealthSnoozeActiveSeconds);

    fprintf(stdout, "[HealthReminder] default=45m, sound=off, presets=20/30/45/60/90, snooze=%ldm, bounds=1..360, wake-guard=OK\n",
            (long)kHealthSnoozeMinutes);

    if (ok) {
        fprintf(stdout, "SELF_TEST_OK\n");
        return 0;
    }
    fwrite("SELF_TEST_FAILED\n", 1, 17, stderr);
    return 1;
}

@end

#pragma mark - SettingsStore

@interface SettingsStore : NSObject
@property (nonatomic, copy) NSArray<NSString *> *pinnedCityIds;
@property (nonatomic, copy) NSArray<CityZone *> *customCities;
@property (nonatomic, assign) BOOL use24Hour;
@property (nonatomic, assign) BOOL showDateInMenu;
@property (nonatomic, assign) BOOL showDateInStatusBar;
@property (nonatomic, assign) BOOL useEnglishLabelInStatusBar;
@property (nonatomic, assign) BOOL showSeconds;
@property (nonatomic, assign) BOOL healthReminderEnabled;
@property (nonatomic, assign) NSInteger healthReminderIntervalMinutes;
@property (nonatomic, assign) BOOL healthReminderSoundEnabled;

+ (NSDictionary *)defaultValues;
- (NSArray<CityZone *> *)allCities;
- (CityZone *)cityWithId:(NSString *)cityId;
- (void)togglePinnedCityId:(NSString *)cityId;
- (CityZone *)addCustomCityWithName:(NSString *)name
                         shortLabel:(NSString *)shortLabel
                         timeZoneId:(NSString *)timeZoneId
                           pinToBar:(BOOL)pinToBar;
- (void)removeCustomCityId:(NSString *)cityId;
@end

@implementation SettingsStore

+ (NSDictionary *)defaultValues {
    return @{
        @"pinnedCityIds": [CityZone defaultPinnedIds] ?: @[],
        @"use24Hour": @YES,
        @"showDateInMenu": @YES,
        @"showDateInStatusBar": @YES,
        @"useEnglishLabelInStatusBar": @YES,
        @"showSeconds": @NO,
        @"healthReminderEnabled": @YES,
        @"healthReminderIntervalMinutes": @45,
        @"healthReminderSoundEnabled": @NO
    };
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [[NSUserDefaults standardUserDefaults] registerDefaults:[SettingsStore defaultValues]];
    }
    return self;
}

- (NSUserDefaults *)ud {
    return [NSUserDefaults standardUserDefaults];
}

- (NSArray<NSString *> *)pinnedCityIds {
    NSArray *ids = [[self ud] arrayForKey:@"pinnedCityIds"];
    if (![ids isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (id obj in ids) {
        if ([obj isKindOfClass:[NSString class]]) [result addObject:obj];
    }
    return [result copy];
}

- (void)setPinnedCityIds:(NSArray<NSString *> *)pinnedCityIds {
    NSArray *ids = pinnedCityIds ?: @[];
    [[self ud] setObject:ids forKey:@"pinnedCityIds"];
}

- (NSArray<CityZone *> *)customCities {
    NSArray *raw = [[self ud] arrayForKey:@"customCities"];
    if (![raw isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray<CityZone *> *result = [NSMutableArray array];
    for (id obj in raw) {
        CityZone *zone = [CityZone fromDictionary:obj];
        if (zone) [result addObject:zone];
    }
    return [result copy];
}

- (void)setCustomCities:(NSArray<CityZone *> *)customCities {
    NSMutableArray *dicts = [NSMutableArray array];
    for (CityZone *zone in customCities ?: @[]) {
        [dicts addObject:[zone toDictionary]];
    }
    [[self ud] setObject:[dicts copy] forKey:@"customCities"];
}

- (BOOL)use24Hour { return [[self ud] boolForKey:@"use24Hour"]; }
- (void)setUse24Hour:(BOOL)v { [[self ud] setBool:v forKey:@"use24Hour"]; }

- (BOOL)showDateInMenu { return [[self ud] boolForKey:@"showDateInMenu"]; }
- (void)setShowDateInMenu:(BOOL)v { [[self ud] setBool:v forKey:@"showDateInMenu"]; }

- (BOOL)showDateInStatusBar { return [[self ud] boolForKey:@"showDateInStatusBar"]; }
- (void)setShowDateInStatusBar:(BOOL)v { [[self ud] setBool:v forKey:@"showDateInStatusBar"]; }

- (BOOL)useEnglishLabelInStatusBar { return [[self ud] boolForKey:@"useEnglishLabelInStatusBar"]; }
- (void)setUseEnglishLabelInStatusBar:(BOOL)v { [[self ud] setBool:v forKey:@"useEnglishLabelInStatusBar"]; }

- (BOOL)showSeconds { return [[self ud] boolForKey:@"showSeconds"]; }
- (void)setShowSeconds:(BOOL)v { [[self ud] setBool:v forKey:@"showSeconds"]; }

- (BOOL)healthReminderEnabled { return [[self ud] boolForKey:@"healthReminderEnabled"]; }
- (void)setHealthReminderEnabled:(BOOL)v { [[self ud] setBool:v forKey:@"healthReminderEnabled"]; }

- (NSInteger)healthReminderIntervalMinutes {
    NSInteger value = [[self ud] integerForKey:@"healthReminderIntervalMinutes"];
    if (![HealthReminderScheduler isValidIntervalMinutes:value]) return 45;
    return value;
}
- (void)setHealthReminderIntervalMinutes:(NSInteger)v {
    if (![HealthReminderScheduler isValidIntervalMinutes:v]) v = 45;
    [[self ud] setInteger:v forKey:@"healthReminderIntervalMinutes"];
}

- (BOOL)healthReminderSoundEnabled { return [[self ud] boolForKey:@"healthReminderSoundEnabled"]; }
- (void)setHealthReminderSoundEnabled:(BOOL)v { [[self ud] setBool:v forKey:@"healthReminderSoundEnabled"]; }

- (NSArray<CityZone *> *)allCities {
    NSMutableArray<CityZone *> *result = [NSMutableArray arrayWithArray:[CityZone builtInCities]];
    [result addObjectsFromArray:self.customCities];
    return [result copy];
}

- (CityZone *)cityWithId:(NSString *)cityId {
    if (cityId.length == 0) return nil;
    for (CityZone *zone in [self allCities]) {
        if ([zone.cityId isEqualToString:cityId]) return zone;
    }
    return nil;
}

- (void)togglePinnedCityId:(NSString *)cityId {
    if (cityId.length == 0) return;
    NSMutableArray<NSString *> *ids = [NSMutableArray arrayWithArray:self.pinnedCityIds];
    if ([ids containsObject:cityId]) {
        [ids removeObject:cityId];
    } else {
        [ids addObject:cityId];
    }
    self.pinnedCityIds = [ids copy];
}

- (CityZone *)addCustomCityWithName:(NSString *)name
                         shortLabel:(NSString *)shortLabel
                         timeZoneId:(NSString *)timeZoneId
                           pinToBar:(BOOL)pinToBar {
    NSString *identifier = [NSString stringWithFormat:@"custom:%@", [NSUUID UUID].UUIDString];
    NSString *label = shortLabel.length > 0 ? shortLabel : name;
    CityZone *zone = [[CityZone alloc] initWithId:identifier
                                             name:name
                                       shortLabel:label
                                     englishLabel:label
                                       timeZoneId:timeZoneId
                                         isCustom:YES];
    NSMutableArray<CityZone *> *zones = [NSMutableArray arrayWithArray:self.customCities];
    [zones addObject:zone];
    self.customCities = [zones copy];
    if (pinToBar) {
        NSMutableArray<NSString *> *ids = [NSMutableArray arrayWithArray:self.pinnedCityIds];
        if (![ids containsObject:identifier]) [ids addObject:identifier];
        self.pinnedCityIds = [ids copy];
    }
    return zone;
}

- (void)removeCustomCityId:(NSString *)cityId {
    if (cityId.length == 0) return;
    NSMutableArray<CityZone *> *zones = [NSMutableArray arrayWithArray:self.customCities];
    NSIndexSet *toRemove = [zones indexesOfObjectsPassingTest:^BOOL(CityZone *obj, NSUInteger idx, BOOL *stop) {
        return [obj.cityId isEqualToString:cityId];
    }];
    [zones removeObjectsAtIndexes:toRemove];
    self.customCities = [zones copy];
    NSMutableArray<NSString *> *ids = [NSMutableArray arrayWithArray:self.pinnedCityIds];
    [ids removeObject:cityId];
    self.pinnedCityIds = [ids copy];
}

@end

#pragma mark - LaunchAgentManager

@interface LaunchAgentManager : NSObject
+ (NSString *)plistPath;
+ (NSString *)executablePath;
+ (BOOL)isEnabled;
+ (BOOL)setEnabled:(BOOL)enabled;
+ (BOOL)runLaunchctl:(NSArray<NSString *> *)arguments;
@end

@implementation LaunchAgentManager

+ (NSString *)plistPath {
    NSString *home = NSHomeDirectory();
    NSString *relative = [NSString stringWithFormat:@"Library/LaunchAgents/%@.plist", kWorldClockBundleIdentifier];
    return [home stringByAppendingPathComponent:relative];
}

+ (NSString *)executablePath {
    return @"/Applications/WorldClock.app/Contents/MacOS/WorldClock";
}

+ (BOOL)isEnabled {
    NSString *path = [self plistPath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return NO;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return NO;
    id plist = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL];
    if (![plist isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *dict = (NSDictionary *)plist;
    if (![dict[@"Label"] isEqual:kWorldClockBundleIdentifier]) return NO;
    if (![dict[@"RunAtLoad"] isKindOfClass:[NSNumber class]] || ![dict[@"RunAtLoad"] boolValue]) return NO;
    NSArray *args = dict[@"ProgramArguments"];
    if (![args isKindOfClass:[NSArray class]]) return NO;
    return [args containsObject:[self executablePath]];
}

+ (BOOL)runLaunchctl:(NSArray<NSString *> *)arguments {
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/bin/launchctl";
    task.arguments = arguments ?: @[];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    @try {
        [task launch];
        [task waitUntilExit];
        return task.terminationStatus == 0;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

+ (BOOL)setEnabled:(BOOL)enabled {
    NSString *path = [self plistPath];
    NSString *domain = [NSString stringWithFormat:@"gui/%u", (unsigned)getuid()];
    NSString *service = [NSString stringWithFormat:@"%@/%@", domain, kWorldClockBundleIdentifier];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (enabled) {
        NSString *dir = [path stringByDeletingLastPathComponent];
        NSError *dirError = nil;
        if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&dirError]) {
            return NO;
        }
        NSDictionary *plist = @{
            @"Label": kWorldClockBundleIdentifier,
            @"ProgramArguments": @[ [self executablePath] ],
            @"RunAtLoad": @YES,
            @"KeepAlive": @NO,
            @"LimitLoadToSessionType": @"Aqua"
        };
        NSError *serError = nil;
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                 options:0
                                                                   error:&serError];
        if (!data || ![data writeToFile:path options:NSDataWritingAtomic error:&serError]) {
            return NO;
        }
        [self runLaunchctl:@[ @"bootout", service ]];
        [self runLaunchctl:@[ @"bootstrap", domain, path ]];
        return [fm fileExistsAtPath:path];
    } else {
        [self runLaunchctl:@[ @"bootout", service ]];
        NSError *removeError = nil;
        if ([fm fileExistsAtPath:path]) {
            [fm removeItemAtPath:path error:&removeError];
        }
        return ![fm fileExistsAtPath:path];
    }
}

@end

#pragma mark - Hover button / visuals for the reminder card

typedef NS_ENUM(NSInteger, WCHoverButtonStyle) {
    WCHoverButtonStylePrimary = 0,
    WCHoverButtonStyleSecondary = 1,
    WCHoverButtonStyleClose = 2
};

@interface WCHoverButton : NSButton
@property (nonatomic, assign) WCHoverButtonStyle style;
@property (nonatomic, assign) BOOL hovered;
@property (nonatomic, assign) BOOL pressed;
@property (nonatomic, copy) NSString *displayTitle;
@property (nonatomic, strong) NSTrackingArea *hoverTrackingArea;
- (instancetype)initWithStyle:(WCHoverButtonStyle)style
                        title:(NSString *)title
                       target:(id)target
                       action:(SEL)action
                      tooltip:(NSString *)tooltip;
- (void)refreshAppearance;
@end

@implementation WCHoverButton

- (instancetype)initWithStyle:(WCHoverButtonStyle)style
                        title:(NSString *)title
                       target:(id)target
                       action:(SEL)action
                      tooltip:(NSString *)tooltip {
    self = [super initWithFrame:NSZeroRect];
    if (self) {
        _style = style;
        _displayTitle = [title copy];
        _hovered = NO;
        _pressed = NO;
        self.bordered = NO;
        self.bezelStyle = NSBezelStyleRegularSquare;
        self.buttonType = NSButtonTypeMomentaryChange;
        self.focusRingType = NSFocusRingTypeNone;
        self.wantsLayer = YES;
        self.layer.masksToBounds = YES;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.cornerRadius = (style == WCHoverButtonStyleClose) ? 13.0 : 19.0;
        self.target = target;
        self.action = action;
        self.toolTip = tooltip;
        self.title = title ?: @"";
        self.cell.alignment = NSTextAlignmentCenter;
        self.cell.lineBreakMode = NSLineBreakByClipping;
        self.imagePosition = NSNoImage;
        [self refreshAppearance];
    }
    return self;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverTrackingArea) {
        [self removeTrackingArea:self.hoverTrackingArea];
        self.hoverTrackingArea = nil;
    }
    NSTrackingAreaOptions opts = NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect;
    self.hoverTrackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:self.hoverTrackingArea];
}

- (void)mouseEntered:(NSEvent *)event {
    self.hovered = YES;
    [self refreshAppearance];
}

- (void)mouseExited:(NSEvent *)event {
    self.hovered = NO;
    [self refreshAppearance];
}

- (void)highlight:(BOOL)flag {
    [super highlight:flag];
    self.pressed = flag;
    [self refreshAppearance];
}

- (void)resetCursorRects {
    [super resetCursorRects];
    [self addCursorRect:self.bounds cursor:NSCursor.pointingHandCursor];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearance];
}

- (void)refreshAppearance {
    NSAppearance *app = self.effectiveAppearance;
    BOOL dark = WCIsDarkAppearance(app);
    NSColor *backgroundColor = nil;
    NSColor *borderColor = nil;
    CGFloat borderWidth = 0.0;
    NSColor *textColor = nil;
    NSFont *font = nil;

    switch (self.style) {
        case WCHoverButtonStylePrimary: {
            NSColor *accent = WCResolvedColor([NSColor controlAccentColor], app) ?: [NSColor systemBlueColor];
            if (self.hovered) {
                accent = [accent blendedColorWithFraction:0.14 ofColor:[NSColor whiteColor]] ?: accent;
            }
            if (self.pressed) {
                accent = [accent blendedColorWithFraction:0.16 ofColor:[NSColor blackColor]] ?: accent;
            }
            backgroundColor = accent;
            textColor = [NSColor whiteColor];
            font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
            break;
        }
        case WCHoverButtonStyleSecondary: {
            CGFloat alpha = dark ? (self.hovered ? 0.18 : 0.10) : (self.hovered ? 0.12 : 0.06);
            if (self.pressed) alpha += 0.04;
            NSColor *base = dark ? [NSColor whiteColor] : [NSColor blackColor];
            backgroundColor = [base colorWithAlphaComponent:alpha];
            borderColor = dark ? [[NSColor whiteColor] colorWithAlphaComponent:0.22]
                               : [[NSColor blackColor] colorWithAlphaComponent:0.12];
            borderWidth = 1.0;
            textColor = WCResolvedColor([NSColor labelColor], app) ?: [NSColor labelColor];
            font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium];
            break;
        }
        case WCHoverButtonStyleClose: {
            CGFloat alpha = 0.0;
            if (self.hovered || self.pressed) alpha = dark ? 0.16 : 0.09;
            backgroundColor = [[NSColor whiteColor] colorWithAlphaComponent:0.0];
            if (alpha > 0.0) {
                NSColor *base = dark ? [NSColor whiteColor] : [NSColor blackColor];
                backgroundColor = [base colorWithAlphaComponent:alpha];
            }
            textColor = WCResolvedColor([NSColor secondaryLabelColor], app) ?: [NSColor secondaryLabelColor];
            font = [NSFont systemFontOfSize:16.0 weight:NSFontWeightMedium];
            break;
        }
    }

    self.layer.backgroundColor = backgroundColor ? backgroundColor.CGColor : [NSColor clearColor].CGColor;
    self.layer.borderWidth = borderWidth;
    self.layer.borderColor = borderColor ? borderColor.CGColor : [NSColor clearColor].CGColor;

    NSString *title = self.displayTitle ?: @"";
    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.alignment = NSTextAlignmentCenter;
    paragraph.lineBreakMode = NSLineBreakByClipping;
    NSDictionary *attrs = @{
        NSFontAttributeName: font ?: [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: textColor ?: [NSColor labelColor],
        NSParagraphStyleAttributeName: paragraph
    };
    self.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:attrs];
}

@end

@interface WCIconBadgeView : NSView
@property (nonatomic, strong) CAGradientLayer *gradientLayer;
@property (nonatomic, strong) NSImageView *symbolView;
- (void)refreshAppearance;
@end

@implementation WCIconBadgeView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 14.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = [[NSColor whiteColor] colorWithAlphaComponent:0.28].CGColor;

        _gradientLayer = [CAGradientLayer layer];
        _gradientLayer.startPoint = CGPointMake(0.0, 1.0);
        _gradientLayer.endPoint = CGPointMake(1.0, 0.0);
        [self.layer insertSublayer:_gradientLayer atIndex:0];

        NSImage *symbol = [NSImage imageWithSystemSymbolName:@"drop.fill" accessibilityDescription:@"喝水提醒"];
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:23.0 weight:NSFontWeightSemibold];
        NSImage *configured = [symbol imageWithSymbolConfiguration:cfg] ?: symbol;
        _symbolView = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _symbolView.image = configured;
        _symbolView.imageScaling = NSImageScaleProportionallyUpOrDown;
        _symbolView.contentTintColor = [NSColor whiteColor];
        _symbolView.autoresizingMask = 0;
        [self addSubview:_symbolView];
        [self refreshAppearance];
    }
    return self;
}

- (void)layout {
    [super layout];
    self.gradientLayer.frame = self.bounds;
    CGFloat side = 25.0;
    self.symbolView.frame = NSMakeRect(round((self.bounds.size.width - side) / 2.0),
                                       round((self.bounds.size.height - side) / 2.0) + 0.5,
                                       side, side);
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearance];
}

- (void)refreshAppearance {
    BOOL dark = WCIsDarkAppearance(self.effectiveAppearance);
    NSColor *top = dark
        ? [NSColor colorWithSRGBRed:0.34 green:0.78 blue:1.00 alpha:1.0]
        : [NSColor colorWithSRGBRed:0.38 green:0.82 blue:1.00 alpha:1.0];
    NSColor *bottom = dark
        ? [NSColor colorWithSRGBRed:0.02 green:0.42 blue:0.92 alpha:1.0]
        : [NSColor colorWithSRGBRed:0.04 green:0.47 blue:0.96 alpha:1.0];
    self.gradientLayer.colors = @[ (id)top.CGColor, (id)bottom.CGColor ];
    self.gradientLayer.locations = @[ @0.0, @1.0 ];
    self.layer.borderColor = [[NSColor whiteColor] colorWithAlphaComponent:dark ? 0.22 : 0.35].CGColor;
}

@end

@interface WCSheenView : NSView
- (void)refreshAppearance;
@end

@implementation WCSheenView

- (CALayer *)makeBackingLayer {
    return [CAGradientLayer layer];
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.wantsLayer = YES;
        if ([self.layer isKindOfClass:[CAGradientLayer class]]) {
            CAGradientLayer *g = (CAGradientLayer *)self.layer;
            g.startPoint = CGPointMake(0.5, 1.0);
            g.endPoint = CGPointMake(0.5, 0.0);
            g.locations = @[ @0.0, @0.38, @1.0 ];
        }
        [self refreshAppearance];
    }
    return self;
}

- (void)layout {
    [super layout];
    self.layer.frame = self.superview.bounds;
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearance];
}

- (void)refreshAppearance {
    BOOL dark = WCIsDarkAppearance(self.effectiveAppearance);
    NSColor *top = [[NSColor whiteColor] colorWithAlphaComponent:dark ? 0.11 : 0.40];
    NSColor *mid = [[NSColor whiteColor] colorWithAlphaComponent:dark ? 0.035 : 0.12];
    NSColor *bottom = [[NSColor whiteColor] colorWithAlphaComponent:0.0];
    if ([self.layer isKindOfClass:[CAGradientLayer class]]) {
        CAGradientLayer *g = (CAGradientLayer *)self.layer;
        g.colors = @[ (id)top.CGColor, (id)mid.CGColor, (id)bottom.CGColor ];
    }
}

- (NSView *)hitTest:(NSPoint)point {
    return nil;
}

@end

@interface WCVisualEffectView : NSVisualEffectView
@property (nonatomic, copy) void (^onAppearanceChange)(void);
- (void)refreshAppearance;
@end

@implementation WCVisualEffectView

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearance];
    if (self.onAppearanceChange) self.onAppearanceChange();
}

- (void)refreshAppearance {
    BOOL dark = WCIsDarkAppearance(self.effectiveAppearance);
    NSColor *border = dark
        ? [[NSColor whiteColor] colorWithAlphaComponent:0.16]
        : [[NSColor blackColor] colorWithAlphaComponent:0.10];
    self.layer.borderWidth = 1.0;
    self.layer.borderColor = border.CGColor;
}

@end

#pragma mark - HealthReminderBubbleController

@interface HealthReminderBubbleController : NSObject
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSTextField *subtitleLabel; // detail line with minutes
@property (nonatomic, weak) NSStatusBarButton *lastButton;
@property (nonatomic, copy) void (^onAcknowledge)(void);
@property (nonatomic, copy) void (^onSnooze)(void);
@property (nonatomic, assign) BOOL visibleState;
@property (nonatomic, assign) NSInteger animationGeneration;
@property (nonatomic, strong) WCVisualEffectView *effectView;
@property (nonatomic, strong) WCSheenView *sheenView;
@property (nonatomic, strong) WCIconBadgeView *iconBadge;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *detailLabel;
@property (nonatomic, strong) NSView *separatorView;
@property (nonatomic, strong) WCHoverButton *primaryButton;
@property (nonatomic, strong) WCHoverButton *secondaryButton;
@property (nonatomic, strong) WCHoverButton *closeButton;

- (BOOL)isVisible;
- (void)showAnchoredToButton:(NSStatusBarButton *)button intervalMinutes:(NSInteger)minutes playSound:(BOOL)playSound;
- (void)dismiss;
- (void)repositionIfVisibleForButton:(NSStatusBarButton *)button;
- (void)handleAcknowledge;
- (void)handleSnooze;
@end

@implementation HealthReminderBubbleController

- (instancetype)init {
    self = [super init];
    if (self) {
        _visibleState = NO;
        _animationGeneration = 0;
    }
    return self;
}

- (BOOL)isVisible {
    return self.visibleState;
}

- (void)ensurePanelCreated {
    if (self.panel) return;

    NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, kCardWidth, kCardHeight)
                                                 styleMask:NSWindowStyleMaskNonactivatingPanel
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
    panel.opaque = NO;
    panel.backgroundColor = [NSColor clearColor];
    panel.hasShadow = YES;
    panel.level = NSPopUpMenuWindowLevel; // 101, same level as v1.0.1 (stays above full-screen apps)
    panel.becomesKeyOnlyIfNeeded = YES;
    panel.hidesOnDeactivate = NO;
    panel.releasedWhenClosed = NO;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                               NSWindowCollectionBehaviorIgnoresCycle |
                               NSWindowCollectionBehaviorFullScreenAuxiliary;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.title = @"该喝口水啦";
    panel.hasShadow = YES;

    WCVisualEffectView *effect = [[WCVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, kCardWidth, kCardHeight)];
    effect.material = NSVisualEffectMaterialPopover;
    effect.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    effect.state = NSVisualEffectStateActive;
    effect.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    effect.wantsLayer = YES;
    effect.layer.cornerRadius = 20.0;
    effect.layer.cornerCurve = kCACornerCurveContinuous;
    effect.layer.masksToBounds = YES;
    effect.layer.borderWidth = 1.0;
    panel.contentView = effect;

    WCSheenView *sheen = [[WCSheenView alloc] initWithFrame:effect.bounds];
    sheen.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [effect addSubview:sheen];

    WCIconBadgeView *badge = [[WCIconBadgeView alloc] initWithFrame:NSMakeRect(22, 132, 48, 48)];
    [effect addSubview:badge];

    NSTextField *title = [NSTextField labelWithString:@"该喝口水啦"];
    title.font = [NSFont systemFontOfSize:18.0 weight:NSFontWeightSemibold];
    title.textColor = [NSColor labelColor];
    title.frame = NSMakeRect(84, 156, 244, 24);
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    [effect addSubview:title];

    NSTextField *subtitle = [NSTextField labelWithString:@"站起来活动一下，给身体补充点水分"];
    subtitle.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular];
    subtitle.textColor = [NSColor secondaryLabelColor];
    subtitle.frame = NSMakeRect(84, 136, 272, 17);
    subtitle.lineBreakMode = NSLineBreakByTruncatingTail;
    [effect addSubview:subtitle];

    NSTextField *detail = [NSTextField labelWithString:@"已连续 45 分钟，起身拉伸、远眺放松一下"];
    detail.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
    detail.textColor = [NSColor tertiaryLabelColor];
    detail.frame = NSMakeRect(84, 118, 272, 15);
    detail.lineBreakMode = NSLineBreakByTruncatingTail;
    [effect addSubview:detail];

    NSView *separator = [[NSView alloc] initWithFrame:NSMakeRect(22, 103, kCardWidth - 44.0, 1.0)];
    separator.wantsLayer = YES;
    separator.autoresizingMask = NSViewMinYMargin;
    [effect addSubview:separator];

    WCHoverButton *close = [[WCHoverButton alloc] initWithStyle:WCHoverButtonStyleClose
                                                          title:@"×"
                                                         target:self
                                                         action:@selector(handleAcknowledge)
                                                        tooltip:@"关闭并重新计时"];
    close.frame = NSMakeRect(kCardWidth - 14.0 - 26.0, kCardHeight - 14.0 - 26.0, 26.0, 26.0);
    close.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [effect addSubview:close];

    WCHoverButton *primary = [[WCHoverButton alloc] initWithStyle:WCHoverButtonStylePrimary
                                                            title:@"去喝杯水"
                                                           target:self
                                                           action:@selector(handleAcknowledge)
                                                          tooltip:@"去喝杯水，开始下一轮计时"];
    primary.frame = NSMakeRect(22, 22, 172, 38);
    primary.autoresizingMask = NSViewMaxYMargin;
    primary.keyEquivalent = @"\r";
    [effect addSubview:primary];

    WCHoverButton *secondary = [[WCHoverButton alloc] initWithStyle:WCHoverButtonStyleSecondary
                                                              title:@"稍后 5 分钟"
                                                             target:self
                                                             action:@selector(handleSnooze)
                                                            tooltip:@"5 分钟后再次提醒"];
    secondary.frame = NSMakeRect(204, 22, 154, 38);
    secondary.autoresizingMask = NSViewMaxYMargin;
    [effect addSubview:secondary];

    self.panel = panel;
    self.effectView = effect;
    self.sheenView = sheen;
    self.iconBadge = badge;
    self.titleLabel = title;
    self.detailLabel = detail;
    self.subtitleLabel = detail;
    self.separatorView = separator;
    self.closeButton = close;
    self.primaryButton = primary;
    self.secondaryButton = secondary;

    __weak typeof(self) weakSelf = self;
    effect.onAppearanceChange = ^{
        [weakSelf refreshCardAppearance];
    };
    [self refreshCardAppearance];
    panel.alphaValue = 0.0;
}

- (void)refreshCardAppearance {
    if (!self.effectView) return;
    NSAppearance *app = self.effectView.effectiveAppearance;
    BOOL dark = WCIsDarkAppearance(app);
    [self.effectView refreshAppearance];
    [self.sheenView refreshAppearance];
    [self.iconBadge refreshAppearance];
    NSColor *sepColor = dark ? [[NSColor whiteColor] colorWithAlphaComponent:0.14]
                             : [[NSColor blackColor] colorWithAlphaComponent:0.09];
    self.separatorView.layer.backgroundColor = sepColor.CGColor;
    self.titleLabel.textColor = [NSColor labelColor];
    self.detailLabel.textColor = [NSColor tertiaryLabelColor];
    [self.primaryButton refreshAppearance];
    [self.secondaryButton refreshAppearance];
    [self.closeButton refreshAppearance];
}

- (NSRect)frameBelowButton:(NSStatusBarButton *)button {
    NSScreen *targetScreen = [NSScreen mainScreen];
    NSPoint mouse = [NSEvent mouseLocation];
    for (NSScreen *screen in [NSScreen screens]) {
        if (NSPointInRect(mouse, screen.frame)) {
            targetScreen = screen;
            break;
        }
    }
    NSWindow *buttonWindow = button.window;
    if (buttonWindow) {
        NSRect windowFrame = buttonWindow.frame;
        if (!targetScreen) targetScreen = buttonWindow.screen ?: [NSScreen mainScreen];
        if (targetScreen) {
            NSRect visible = targetScreen.visibleFrame;
            BOOL validButtonWindow = (windowFrame.size.width > 0.0 &&
                                      windowFrame.size.height > 0.0 &&
                                      NSIntersectsRect(windowFrame, targetScreen.frame));
            NSRect frame;
            if (validButtonWindow) {
                frame = NSMakeRect(round(NSMidX(windowFrame) - kCardWidth / 2.0),
                                   round(NSMinY(windowFrame) - kCardHeight - 8.0),
                                   kCardWidth, kCardHeight);
                if (frame.origin.x < visible.origin.x + 8.0) frame.origin.x = visible.origin.x + 8.0;
                if (NSMaxX(frame) > NSMaxX(visible) - 8.0) frame.origin.x = NSMaxX(visible) - 8.0 - kCardWidth;
                if (frame.origin.y < visible.origin.y + 8.0) frame.origin.y = visible.origin.y + 8.0;
                if (NSMaxY(frame) > NSMaxY(visible) - 8.0) frame.origin.y = NSMaxY(visible) - 8.0 - kCardHeight;
            } else {
                // Menu bar hidden (e.g. full-screen app): float near top-right.
                frame = NSMakeRect(NSMaxX(visible) - kCardWidth - 14.0,
                                   NSMaxY(visible) - kCardHeight - 14.0,
                                   kCardWidth, kCardHeight);
            }
            return frame;
        }
    }
    if (!targetScreen) targetScreen = [NSScreen screens].firstObject;
    if (targetScreen) {
        NSRect visible = targetScreen.visibleFrame;
        return NSMakeRect(NSMaxX(visible) - kCardWidth - 14.0,
                          NSMaxY(visible) - kCardHeight - 14.0,
                          kCardWidth, kCardHeight);
    }
    return NSMakeRect(100, 100, kCardWidth, kCardHeight);
}

- (void)showAnchoredToButton:(NSStatusBarButton *)button intervalMinutes:(NSInteger)minutes playSound:(BOOL)playSound {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showAnchoredToButton:button intervalMinutes:minutes playSound:playSound];
        });
        return;
    }
    [self ensurePanelCreated];
    self.lastButton = button;
    NSInteger safeMinutes = minutes > 0 ? minutes : 45;
    self.subtitleLabel.stringValue = [NSString stringWithFormat:@"已连续 %ld 分钟，起身拉伸、远眺放松一下", (long)safeMinutes];
    self.panel.level = NSPopUpMenuWindowLevel;
    self.panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorIgnoresCycle |
                                    NSWindowCollectionBehaviorFullScreenAuxiliary;
    [self refreshCardAppearance];

    NSRect finalFrame = [self frameBelowButton:button];
    self.animationGeneration += 1;
    NSInteger generation = self.animationGeneration;
    BOOL alreadyVisible = self.visibleState;
    self.visibleState = YES;

    if (alreadyVisible) {
        self.panel.alphaValue = 1.0;
        [self.panel setFrameOrigin:finalFrame.origin];
        [self.panel orderFrontRegardless];
    } else {
        NSRect startFrame = finalFrame;
        startFrame.origin.y -= 8.0;
        [self.panel setFrame:startFrame display:NO];
        self.panel.alphaValue = 0.0;
        [self.panel orderFrontRegardless];
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = 0.28;
            context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            self.panel.animator.alphaValue = 1.0;
            [self.panel.animator setFrameOrigin:finalFrame.origin];
        } completionHandler:^{
            if (generation == self.animationGeneration && self.visibleState) {
                self.panel.alphaValue = 1.0;
                [self.panel setFrameOrigin:finalFrame.origin];
            }
        }];
    }

    if (playSound) {
        NSSound *sound = [NSSound soundNamed:@"Glass"];
        if (!sound) sound = [NSSound soundNamed:@"Tink"];
        [sound play];
    }
}

- (void)dismiss {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self dismiss]; });
        return;
    }
    if (!self.visibleState && !(self.panel && self.panel.isVisible)) {
        if (self.panel) self.panel.alphaValue = 1.0;
        return;
    }
    self.visibleState = NO;
    self.animationGeneration += 1;
    NSInteger generation = self.animationGeneration;
    NSPanel *panel = self.panel;
    if (!panel || !panel.isVisible) {
        if (panel) panel.alphaValue = 1.0;
        return;
    }
    NSRect endFrame = panel.frame;
    endFrame.origin.y -= 6.0;
    __weak typeof(self) weakSelf = self;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.20;
        context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
        panel.animator.alphaValue = 0.0;
        [panel.animator setFrameOrigin:endFrame.origin];
    } completionHandler:^{
        HealthReminderBubbleController *strongSelf = weakSelf;
        if (!strongSelf) {
            [panel orderOut:nil];
            return;
        }
        if (generation == strongSelf.animationGeneration && !strongSelf.visibleState) {
            [panel orderOut:nil];
            panel.alphaValue = 1.0;
        }
    }];
}

- (void)repositionIfVisibleForButton:(NSStatusBarButton *)button {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self repositionIfVisibleForButton:button];
        });
        return;
    }
    if (!self.visibleState || !self.panel) return;
    self.panel.level = NSPopUpMenuWindowLevel;
    self.panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorIgnoresCycle |
                                    NSWindowCollectionBehaviorFullScreenAuxiliary;
    NSRect frame = [self frameBelowButton:button];
    if (!self.panel.isVisible) {
        self.panel.alphaValue = 1.0;
    }
    [self.panel setFrameOrigin:frame.origin];
    [self.panel orderFrontRegardless];
}

- (void)handleAcknowledge {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleAcknowledge]; });
        return;
    }
    void (^callback)(void) = self.onAcknowledge;
    [self dismiss];
    if (callback) callback();
}

- (void)handleSnooze {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleSnooze]; });
        return;
    }
    void (^callback)(void) = self.onSnooze;
    [self dismiss];
    if (callback) callback();
}

@end

#pragma mark - AppDelegate

@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (nonatomic, strong) SettingsStore *store;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenu *menu;
@property (nonatomic, strong) NSTimer *refreshTimer;
@property (nonatomic, copy) NSString *statusFlashText;
@property (nonatomic, strong) NSTimer *flashTimer;
@property (nonatomic, strong) HealthReminderBubbleController *healthBubble;
@property (nonatomic, strong) HealthActivityTracker *healthTracker;
@property (nonatomic, strong) NSTimer *healthTimer;
@property (nonatomic, assign) BOOL systemAsleep;
@property (nonatomic, assign) BOOL screensAsleep;
@property (nonatomic, assign) BOOL screenLocked;
@property (nonatomic, assign) BOOL menuOpen;
@property (nonatomic, strong) NSMutableArray *notificationTokens;
@property (nonatomic, strong) NSMutableArray *distributedTokens;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self applicationDidFinishLaunching:notification];
        });
        return;
    }
    self.notificationTokens = [NSMutableArray array];
    self.distributedTokens = [NSMutableArray array];
    self.menuOpen = NO;
    self.store = [[SettingsStore alloc] init];
    self.healthTracker = [[HealthActivityTracker alloc] init];
    self.systemAsleep = NO;
    self.screensAsleep = NO;
    self.screenLocked = WCIsScreenLocked();

    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    self.menu = [[NSMenu alloc] initWithTitle:@"WorldClock"];
    self.menu.delegate = self;
    self.menu.autoenablesItems = NO;
    self.statusItem.menu = self.menu;
    self.statusItem.button.toolTip = @"WorldClock — 点击查看多地区时间";

    self.healthBubble = [[HealthReminderBubbleController alloc] init];
    __weak typeof(self) weakSelf = self;
    self.healthBubble.onAcknowledge = ^{
        [weakSelf resetHealthReminderTimer];
    };
    self.healthBubble.onSnooze = ^{
        [weakSelf snoozeHealthReminder];
    };

    [self registerNotifications];
    [self updateStatusBarTitle];
    [self rebuildMenu];
    [self scheduleNextTick];
    [self resetHealthReminderTimer];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
    [self.flashTimer invalidate];
    self.flashTimer = nil;
    [self.healthTimer invalidate];
    self.healthTimer = nil;
    [self.healthBubble dismiss];
    NSWorkspace *workspace = [NSWorkspace sharedWorkspace];
    NSNotificationCenter *workspaceCenter = [workspace notificationCenter];
    NSNotificationCenter *defaultCenter = [NSNotificationCenter defaultCenter];
    NSDistributedNotificationCenter *distributed = [NSDistributedNotificationCenter defaultCenter];
    for (id token in self.notificationTokens) {
        [defaultCenter removeObserver:token];
        [workspaceCenter removeObserver:token];
    }
    [self.notificationTokens removeAllObjects];
    for (id token in self.distributedTokens) {
        [distributed removeObserver:token];
    }
    [self.distributedTokens removeAllObjects];
    [defaultCenter removeObserver:self];
    [workspaceCenter removeObserver:self];
    [distributed removeObserver:self];
}

#pragma mark Notifications (all delivered on the main queue)

- (void)registerNotifications {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self registerNotifications]; });
        return;
    }
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    NSNotificationCenter *workspaceCenter = [[NSWorkspace sharedWorkspace] notificationCenter];
    NSOperationQueue *mainQueue = [NSOperationQueue mainQueue];
    __weak typeof(self) weakSelf = self;

    void (^add)(NSNotificationCenter *, NSString *) = ^(NSNotificationCenter *nc, NSString *name) {
        id token = [nc addObserverForName:name object:nil queue:mainQueue usingBlock:^(NSNotification *note) {
            [weakSelf handleEnvironmentChange];
        }];
        if (token) [self.notificationTokens addObject:token];
    };

    // NSCalendarDayChangedNotification is posted by CoreFoundation's
    // __postAndResetMidnight on a background dispatch queue; using
    // queue:[NSOperationQueue mainQueue] guarantees the handler runs on the
    // main thread (root cause of both v1.0.1 crashes).
    add(center, NSSystemTimeZoneDidChangeNotification);
    add(center, NSCalendarDayChangedNotification);
    add(center, NSSystemClockDidChangeNotification);

    id workspaceToken = [workspaceCenter addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:mainQueue usingBlock:^(NSNotification *note) {
        [weakSelf handleWakeNotification];
    }];
    if (workspaceToken) [self.notificationTokens addObject:workspaceToken];

    workspaceToken = [workspaceCenter addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:mainQueue usingBlock:^(NSNotification *note) {
        [weakSelf handleWillSleepNotification];
    }];
    if (workspaceToken) [self.notificationTokens addObject:workspaceToken];

    workspaceToken = [workspaceCenter addObserverForName:NSWorkspaceScreensDidSleepNotification object:nil queue:mainQueue usingBlock:^(NSNotification *note) {
        [weakSelf handleScreensDidSleepNotification];
    }];
    if (workspaceToken) [self.notificationTokens addObject:workspaceToken];

    workspaceToken = [workspaceCenter addObserverForName:NSWorkspaceScreensDidWakeNotification object:nil queue:mainQueue usingBlock:^(NSNotification *note) {
        [weakSelf handleScreensDidWakeNotification];
    }];
    if (workspaceToken) [self.notificationTokens addObject:workspaceToken];

    workspaceToken = [workspaceCenter addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil queue:mainQueue usingBlock:^(NSNotification *note) {
        [weakSelf handleActiveSpaceChanged];
    }];
    if (workspaceToken) [self.notificationTokens addObject:workspaceToken];

    id screenToken = [center addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil queue:mainQueue usingBlock:^(NSNotification *note) {
        [weakSelf handleActiveSpaceChanged];
    }];
    if (screenToken) [self.notificationTokens addObject:screenToken];

    // Screen lock/unlock are posted on the distributed notification center.
    NSDistributedNotificationCenter *distributed = [NSDistributedNotificationCenter defaultCenter];
    id lockToken = [distributed addObserverForName:@"com.apple.screenIsLocked" object:nil queue:mainQueue usingBlock:^(NSNotification *note) {
        [weakSelf handleScreenLockedNotification];
    }];
    if (lockToken) [self.distributedTokens addObject:lockToken];
    id unlockToken = [distributed addObserverForName:@"com.apple.screenIsUnlocked" object:nil queue:mainQueue usingBlock:^(NSNotification *note) {
        [weakSelf handleScreenUnlockedNotification];
    }];
    if (unlockToken) [self.distributedTokens addObject:unlockToken];
}

- (void)handleActiveSpaceChanged {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleActiveSpaceChanged]; });
        return;
    }
    if (self.healthBubble.isVisible) {
        [self.healthBubble repositionIfVisibleForButton:self.statusItem.button];
    }
}

- (void)handleWakeNotification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleWakeNotification]; });
        return;
    }
    // System wake implies the display is awake too; sync the lock state from
    // the session dictionary so a lock screen after wake keeps sampling paused.
    self.systemAsleep = NO;
    self.screensAsleep = NO;
    self.screenLocked = WCIsScreenLocked();
    [self resumeHealthSamplingAfterWake];
    [self refreshAll];
}

- (void)handleWillSleepNotification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleWillSleepNotification]; });
        return;
    }
    self.systemAsleep = YES;
    [self pauseHealthSamplingAtSec:WCMonotonicSeconds()];
}

- (void)handleScreensDidSleepNotification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleScreensDidSleepNotification]; });
        return;
    }
    self.screensAsleep = YES;
    [self pauseHealthSamplingAtSec:WCMonotonicSeconds()];
}

- (void)handleScreensDidWakeNotification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleScreensDidWakeNotification]; });
        return;
    }
    self.screensAsleep = NO;
    [self resumeHealthSamplingAfterWake];
}

- (void)handleScreenLockedNotification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleScreenLockedNotification]; });
        return;
    }
    self.screenLocked = YES;
    [self pauseHealthSamplingAtSec:WCMonotonicSeconds()];
}

- (void)handleScreenUnlockedNotification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleScreenUnlockedNotification]; });
        return;
    }
    self.screenLocked = NO;
    [self resumeHealthSamplingAfterWake];
}

- (void)handleEnvironmentChange {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleEnvironmentChange]; });
        return;
    }
    [self refreshAll];
}

#pragma mark Refresh loop

- (void)refreshAll {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshAll]; });
        return;
    }
    [self updateStatusBarTitle];
    [self updateVisibleMenuItemTitles];
    [self scheduleNextTick];
}

- (void)scheduleNextTick {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self scheduleNextTick]; });
        return;
    }
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
    NSDate *now = [NSDate date];
    NSCalendar *cal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    NSDateComponents *comps = [cal components:(NSCalendarUnitSecond | NSCalendarUnitNanosecond) fromDate:now];
    double fraction = (double)comps.nanosecond / 1e9;
    BOOL showSeconds = self.store.showSeconds;
    double delay;
    if (showSeconds) {
        delay = 1.0 - fraction + 0.05;
    } else {
        delay = 60.0 - ((double)comps.second + fraction) + 0.05;
    }
    delay = fmax(delay, 0.05);
    __weak typeof(self) weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:delay repeats:NO block:^(NSTimer *t) {
        [weakSelf refreshAll];
    }];
    timer.tolerance = showSeconds ? 0.05 : 0.25;
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.refreshTimer = timer;
}

- (void)updateStatusBarTitle {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updateStatusBarTitle]; });
        return;
    }
    NSStatusBarButton *button = self.statusItem.button;
    if (!button) return;
    NSString *plain = nil;
    if (self.statusFlashText.length > 0) {
        plain = self.statusFlashText;
    } else {
        NSDate *now = [NSDate date];
        NSMutableArray<NSString *> *segments = [NSMutableArray array];
        BOOL use24 = self.store.use24Hour;
        BOOL showSeconds = self.store.showSeconds;
        BOOL showDate = self.store.showDateInStatusBar;
        BOOL useEnglish = self.store.useEnglishLabelInStatusBar;
        for (NSString *cityId in self.store.pinnedCityIds) {
            CityZone *city = [self.store cityWithId:cityId];
            if (!city) continue;
            NSString *segment = [ClockFormatter formattedStatusBarSegmentForCity:city
                                                                             date:now
                                                                        use24Hour:use24
                                                                      showSeconds:showSeconds
                                                                         showDate:showDate
                                                                       useEnglish:useEnglish];
            if (segment.length > 0) [segments addObject:segment];
        }
        plain = segments.count > 0 ? [segments componentsJoinedByString:@"  "] : @"世界时钟";
    }
    NSFont *font = [NSFont monospacedDigitSystemFontOfSize:[NSFont systemFontSize] weight:NSFontWeightRegular];
    NSAttributedString *attr = [[NSAttributedString alloc] initWithString:plain attributes:@{ NSFontAttributeName: font }];
    button.attributedTitle = attr;
}

- (void)updateVisibleMenuItemTitles {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updateVisibleMenuItemTitles]; });
        return;
    }
    // Never mutate menu items while the menu is being tracked; rebuildMenu
    // has already rendered fresh titles when the menu opened, and we refresh
    // again in menuDidClose:.
    if (self.menuOpen) return;
    NSDate *now = [NSDate date];
    NSMenu *menu = self.menu;
    if (!menu) return;
    NSArray<NSMenuItem *> *items = [menu.itemArray copy];
    for (NSMenuItem *item in items) {
        id represented = item.representedObject;
        if (![represented isKindOfClass:[NSString class]]) continue;
        CityZone *city = [self.store cityWithId:(NSString *)represented];
        if (!city) continue;
        // Extra guard: ensure the item is still part of the live menu.
        if (![menu.itemArray containsObject:item]) continue;
        NSAttributedString *title = [self attributedTitleForCity:city date:now];
        if (title) [item setAttributedTitle:title];
    }
}

- (void)menuWillOpen:(NSMenu *)menu {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self menuWillOpen:menu]; });
        return;
    }
    self.menuOpen = YES;
    [self updateStatusBarTitle];
    [self rebuildMenu];
}

- (void)menuDidClose:(NSMenu *)menu {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self menuDidClose:menu]; });
        return;
    }
    self.menuOpen = NO;
    [self refreshAll];
}

- (NSAttributedString *)attributedTitleForCity:(CityZone *)city date:(NSDate *)date {
    NSFont *bodyFont = [NSFont monospacedDigitSystemFontOfSize:[NSFont systemFontSize] weight:NSFontWeightRegular];
    NSFont *timeFont = [NSFont monospacedDigitSystemFontOfSize:[NSFont systemFontSize] weight:NSFontWeightMedium];
    NSFont *smallFont = [NSFont monospacedDigitSystemFontOfSize:[NSFont smallSystemFontSize] weight:NSFontWeightRegular];
    if (!date) date = [NSDate date];
    NSTimeZone *tz = city.timeZone;
    if (!tz) {
        NSString *text = [NSString stringWithFormat:@"%@ (无效时区)", city.name ?: @""];
        return [[NSAttributedString alloc] initWithString:text attributes:@{ NSFontAttributeName: bodyFont }];
    }
    BOOL use24 = self.store.use24Hour;
    BOOL showSeconds = self.store.showSeconds;
    BOOL showDateInMenu = self.store.showDateInMenu;
    NSString *timeText = [ClockFormatter formattedTimeForDate:date inTimeZone:tz use24Hour:use24 showSeconds:showSeconds];
    NSString *offsetText = [ClockFormatter utcOffsetStringForDate:date inTimeZone:tz];
    NSInteger dayOffset = [ClockFormatter dayOffsetForDate:date inTimeZone:tz relativeTo:[NSTimeZone systemTimeZone] ?: [NSTimeZone timeZoneForSecondsFromGMT:0]];
    NSString *dayText = @"";
    if (dayOffset > 0) {
        dayText = [NSString stringWithFormat:@"+%ld天", (long)dayOffset];
    } else if (dayOffset < 0) {
        dayText = [NSString stringWithFormat:@"%ld天", (long)dayOffset];
    }
    BOOL pinned = [self.store.pinnedCityIds containsObject:city.cityId];
    NSString *marker = pinned ? @"●" : @" ";

    CGFloat timeTab = (use24 ? (showSeconds ? 160.0 : 136.0) : (showSeconds ? 184.0 : 164.0));
    CGFloat thirdTab = timeTab + (showDateInMenu ? 165.0 : 88.0);
    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.tabStops = @[
        [[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentLeft location:80.0 options:@{}],
        [[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentLeft location:timeTab options:@{}],
        [[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentRight location:thirdTab options:@{}]
    ];

    NSMutableAttributedString *result = [[NSMutableAttributedString alloc] init];
    NSString *cityText = [NSString stringWithFormat:@"%@ %@\t", marker, city.name ?: @""];
    [result appendAttributedString:[[NSAttributedString alloc] initWithString:cityText
                                                                    attributes:@{
        NSFontAttributeName: bodyFont,
        NSParagraphStyleAttributeName: paragraph,
        NSForegroundColorAttributeName: [NSColor labelColor]
    }]];
    NSString *timeTabText = [NSString stringWithFormat:@"%@\t", timeText];
    [result appendAttributedString:[[NSAttributedString alloc] initWithString:timeTabText
                                                                    attributes:@{
        NSFontAttributeName: timeFont,
        NSParagraphStyleAttributeName: paragraph,
        NSForegroundColorAttributeName: [NSColor labelColor]
    }]];
    NSMutableArray<NSString *> *details = [NSMutableArray array];
    if (showDateInMenu) {
        NSString *dateStr = [ClockFormatter formattedDateAndWeekdayForDate:date inTimeZone:tz];
        if (dateStr.length > 0) [details addObject:dateStr];
    }
    if (dayText.length > 0) [details addObject:dayText];
    if (offsetText.length > 0) [details addObject:offsetText];
    NSString *detailText = [[details componentsJoinedByString:@"  "] stringByAppendingString:@"\t"];
    [result appendAttributedString:[[NSAttributedString alloc] initWithString:detailText
                                                                    attributes:@{
        NSFontAttributeName: smallFont,
        NSParagraphStyleAttributeName: paragraph,
        NSForegroundColorAttributeName: [NSColor secondaryLabelColor]
    }]];
    return [result copy];
}

#pragma mark Menu building

- (NSMenuItem *)addItemToMenu:(NSMenu *)menu
                        title:(NSString *)title
                       action:(SEL)action
                       target:(id)target
                keyEquivalent:(NSString *)key {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key ?: @""];
    item.target = target;
    item.enabled = YES;
    [menu addItem:item];
    return item;
}

- (void)rebuildMenu {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self rebuildMenu]; });
        return;
    }
    NSMenu *mainMenu = self.menu;
    if (!mainMenu) return;
    [mainMenu removeAllItems];
    NSDate *now = [NSDate date];

    NSMenuItem *hint = [[NSMenuItem alloc] initWithTitle:@"点击任意城市复制当前时间（● 为菜单栏常驻）"
                                                  action:NULL
                                           keyEquivalent:@""];
    hint.enabled = NO;
    [mainMenu addItem:hint];
    [mainMenu addItem:[NSMenuItem separatorItem]];

    // City rows
    for (CityZone *city in self.store.allCities) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:city.name ?: @""
                                                     action:@selector(copyCityTime:)
                                              keyEquivalent:@""];
        item.target = self;
        item.representedObject = city.cityId;
        NSAttributedString *attr = [self attributedTitleForCity:city date:now];
        if (attr) item.attributedTitle = attr;
        [mainMenu addItem:item];
    }
    [mainMenu addItem:[NSMenuItem separatorItem]];

    // Pinned cities submenu
    NSMenuItem *pinItem = [[NSMenuItem alloc] initWithTitle:@"菜单栏常驻城市" action:NULL keyEquivalent:@""];
    NSMenu *pinMenu = [[NSMenu alloc] initWithTitle:@"菜单栏常驻城市"];
    pinMenu.autoenablesItems = NO;
    for (CityZone *city in self.store.allCities) {
        NSString *label = [city displayLabelUsingEnglish:self.store.useEnglishLabelInStatusBar];
        NSString *title = [NSString stringWithFormat:@"%@（%@）  %@", city.name ?: @"", label, city.timeZoneId ?: @""];
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:@selector(togglePinnedCity:) keyEquivalent:@""];
        item.target = self;
        item.representedObject = city.cityId;
        item.state = [self.store.pinnedCityIds containsObject:city.cityId] ? NSControlStateValueOn : NSControlStateValueOff;
        [pinMenu addItem:item];
    }
    pinItem.submenu = pinMenu;
    [mainMenu addItem:pinItem];

    // Custom cities submenu
    NSMenuItem *customItem = [[NSMenuItem alloc] initWithTitle:@"自定义城市" action:NULL keyEquivalent:@""];
    NSMenu *customMenu = [[NSMenu alloc] initWithTitle:@"自定义城市"];
    customMenu.autoenablesItems = NO;
    [self addItemToMenu:customMenu title:@"新增自定义城市…" action:@selector(addCustomCityDialog) target:self keyEquivalent:@""];
    if (self.store.customCities.count > 0) {
        [customMenu addItem:[NSMenuItem separatorItem]];
        for (CityZone *city in self.store.customCities) {
            NSString *title = [NSString stringWithFormat:@"移除：%@（%@）", city.name ?: @"", city.timeZoneId ?: @""];
            NSMenuItem *item = [self addItemToMenu:customMenu title:title action:@selector(removeCustomCity:) target:self keyEquivalent:@""];
            item.representedObject = city.cityId;
        }
    }
    customItem.submenu = customMenu;
    [mainMenu addItem:customItem];

    // Health reminder submenu
    NSMenuItem *healthItem = [[NSMenuItem alloc] initWithTitle:@"健康提醒" action:NULL keyEquivalent:@""];
    NSMenu *healthMenu = [[NSMenu alloc] initWithTitle:@"健康提醒"];
    healthMenu.autoenablesItems = NO;
    NSMenuItem *enabledItem = [self addItemToMenu:healthMenu
                                             title:@"启用健康提醒"
                                            action:@selector(toggleHealthReminderEnabled)
                                            target:self
                                     keyEquivalent:@""];
    enabledItem.state = self.store.healthReminderEnabled ? NSControlStateValueOn : NSControlStateValueOff;

    NSString *statusTitle;
    if (!self.store.healthReminderEnabled) {
        statusTitle = @"状态：已关闭";
    } else if (self.healthBubble.isVisible) {
        statusTitle = @"状态：提醒已弹出";
    } else {
        NSInteger activeMinutes = (NSInteger)floor(self.healthTracker.accumulatedActiveSec / 60.0);
        if (activeMinutes < 0) activeMinutes = 0;
        double remainingSec = [self.healthTracker remainingActiveSecondsForIntervalMinutes:self.store.healthReminderIntervalMinutes];
        NSInteger remainingMinutes = (NSInteger)ceil(remainingSec / 60.0);
        if (remainingMinutes < 0) remainingMinutes = 0;
        statusTitle = [NSString stringWithFormat:@"本次已活跃 %ld 分钟 · 距下次提醒约 %ld 分钟",
                       (long)activeMinutes, (long)remainingMinutes];
    }
    NSMenuItem *statusItemMenu = [[NSMenuItem alloc] initWithTitle:statusTitle action:NULL keyEquivalent:@""];
    statusItemMenu.enabled = NO;
    [healthMenu addItem:statusItemMenu];
    [healthMenu addItem:[NSMenuItem separatorItem]];

    NSArray<NSNumber *> *presets = @[ @20, @30, @45, @60, @90 ];
    NSInteger currentInterval = self.store.healthReminderIntervalMinutes;
    for (NSNumber *presetNumber in presets) {
        NSInteger preset = presetNumber.integerValue;
        NSString *title = (preset == 45) ? @"每 45 分钟（默认）" : [NSString stringWithFormat:@"每 %ld 分钟", (long)preset];
        NSMenuItem *item = [self addItemToMenu:healthMenu title:title action:@selector(selectHealthInterval:) target:self keyEquivalent:@""];
        item.tag = preset;
        item.state = (currentInterval == preset) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    BOOL isPreset = [presets containsObject:@(currentInterval)];
    NSString *customTitle = isPreset ? @"自定义间隔…"
                                     : [NSString stringWithFormat:@"自定义间隔…（当前 %ld 分钟）", (long)currentInterval];
    NSMenuItem *customIntervalItem = [self addItemToMenu:healthMenu title:customTitle action:@selector(promptCustomHealthInterval) target:self keyEquivalent:@""];
    customIntervalItem.state = isPreset ? NSControlStateValueOff : NSControlStateValueOn;

    [healthMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *soundItem = [self addItemToMenu:healthMenu title:@"提醒提示音" action:@selector(toggleHealthReminderSound) target:self keyEquivalent:@""];
    soundItem.state = self.store.healthReminderSoundEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    [healthMenu addItem:[NSMenuItem separatorItem]];
    [self addItemToMenu:healthMenu title:@"重置计时" action:@selector(resetHealthReminderTimer) target:self keyEquivalent:@""];
    [self addItemToMenu:healthMenu title:@"立即测试提醒" action:@selector(showHealthReminderNow) target:self keyEquivalent:@""];

    healthItem.submenu = healthMenu;
    [mainMenu addItem:healthItem];
    [mainMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *item24 = [self addItemToMenu:mainMenu title:@"24 小时制" action:@selector(toggle24Hour) target:self keyEquivalent:@""];
    item24.state = self.store.use24Hour ? NSControlStateValueOn : NSControlStateValueOff;
    NSMenuItem *itemStatusDate = [self addItemToMenu:mainMenu title:@"菜单栏显示日期" action:@selector(toggleShowDateInStatusBar) target:self keyEquivalent:@""];
    itemStatusDate.state = self.store.showDateInStatusBar ? NSControlStateValueOn : NSControlStateValueOff;
    NSMenuItem *itemEnglish = [self addItemToMenu:mainMenu title:@"菜单栏使用英文缩写" action:@selector(toggleUseEnglishLabelInStatusBar) target:self keyEquivalent:@""];
    itemEnglish.state = self.store.useEnglishLabelInStatusBar ? NSControlStateValueOn : NSControlStateValueOff;
    NSMenuItem *itemMenuDate = [self addItemToMenu:mainMenu title:@"下拉显示日期与星期" action:@selector(toggleShowDate) target:self keyEquivalent:@""];
    itemMenuDate.state = self.store.showDateInMenu ? NSControlStateValueOn : NSControlStateValueOff;
    NSMenuItem *itemSeconds = [self addItemToMenu:mainMenu title:@"显示秒数" action:@selector(toggleShowSeconds) target:self keyEquivalent:@""];
    itemSeconds.state = self.store.showSeconds ? NSControlStateValueOn : NSControlStateValueOff;
    NSMenuItem *itemLogin = [self addItemToMenu:mainMenu title:@"开机自动启动" action:@selector(toggleLaunchAtLogin) target:self keyEquivalent:@""];
    itemLogin.state = [LaunchAgentManager isEnabled] ? NSControlStateValueOn : NSControlStateValueOff;

    [mainMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quitItem = [self addItemToMenu:mainMenu title:@"退出 WorldClock" action:@selector(quitApp) target:self keyEquivalent:@"q"];
    quitItem.target = self;
}

#pragma mark Health reminder scheduling

- (void)scheduleHealthTimer {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self scheduleHealthTimer]; });
        return;
    }
    [self.healthTimer invalidate];
    self.healthTimer = nil;
    if (!self.store.healthReminderEnabled) return;
    if (self.systemAsleep || self.screensAsleep || self.screenLocked) return;
    __weak typeof(self) weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:kHealthSampleInterval repeats:YES block:^(NSTimer *t) {
        [weakSelf handleHealthTimerFired];
    }];
    timer.tolerance = 3.0;
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.healthTimer = timer;
}

- (void)stopHealthTimer {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self stopHealthTimer]; });
        return;
    }
    [self.healthTimer invalidate];
    self.healthTimer = nil;
}

// Sleep / screen sleep / screen lock: stop the wall of 30s ticks completely so
// the app has zero wakeups while asleep, and remember when inactivity began.
- (void)pauseHealthSamplingAtSec:(double)nowSec {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self pauseHealthSamplingAtSec:nowSec]; });
        return;
    }
    [self.healthTracker noteInactiveAtSec:nowSec];
    [self stopHealthTimer];
}

// Wake / screen wake / unlock: reset the dt baseline, apply the >= 15 min away
// reset (clearing snooze and dismissing any stale card) and restart sampling
// only when fully awake and unlocked. Never pops a reminder on wake.
- (void)resumeHealthSamplingAfterWake {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self resumeHealthSamplingAfterWake]; });
        return;
    }
    if (self.systemAsleep || self.screensAsleep || self.screenLocked) return;
    double nowSec = WCMonotonicSeconds();
    BOOL resetByAway = [self.healthTracker noteActiveAtSec:nowSec];
    if (resetByAway && self.healthBubble.isVisible) {
        [self.healthBubble dismiss];
    }
    if (self.store.healthReminderEnabled) {
        [self scheduleHealthTimer];
    }
}

- (void)handleHealthTimerFired {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleHealthTimerFired]; });
        return;
    }
    double nowSec = WCMonotonicSeconds();

    // Fallback lock detection inside the tick (covers missed lock notifications).
    if (WCIsScreenLocked()) {
        if (!self.screenLocked) {
            self.screenLocked = YES;
            [self pauseHealthSamplingAtSec:nowSec];
            return;
        }
    }
    if (self.systemAsleep || self.screensAsleep || self.screenLocked) {
        [self pauseHealthSamplingAtSec:nowSec];
        return;
    }

    double idleSeconds = 0.0;
    BOOL idleAvailable = WCReadHIDIdleSeconds(&idleSeconds);
    if (!idleAvailable) {
        idleAvailable = WCCGEventIdleSeconds(&idleSeconds);
    }
    BOOL displayAssertion = WCHasDisplaySleepAssertion();
    BOOL active = [HealthActivityTracker isActiveWithSystemAsleep:self.systemAsleep
                                                    screensAsleep:self.screensAsleep
                                                     screenLocked:self.screenLocked
                                                      idleSeconds:idleSeconds
                                                     ioKitIdleOK:idleAvailable
                                                displayAssertion:displayAssertion];
    HealthTickResult result = [self.healthTracker recordTickAtSec:nowSec
                                                           active:active
                                                          enabled:self.store.healthReminderEnabled
                                                  intervalMinutes:self.store.healthReminderIntervalMinutes
                                                     popupVisible:self.healthBubble.isVisible];
    NSLog(@"[WorldClock][Health] tick active=%d idle=%.1fs idleOK=%d displayAssertion=%d dt=%.1fs activeTotal=%.1fs remaining=%.1fs fire=%d resetAway=%d",
          active ? 1 : 0, idleSeconds, idleAvailable ? 1 : 0, displayAssertion ? 1 : 0,
          result.dt, result.accumulatedActiveSec,
          [self.healthTracker remainingActiveSecondsForIntervalMinutes:self.store.healthReminderIntervalMinutes],
          result.shouldFire ? 1 : 0, result.resetByAway ? 1 : 0);

    if (result.resetByAway && self.healthBubble.isVisible) {
        [self.healthBubble dismiss];
    }
    if (result.shouldFire) {
        [self showHealthReminderNow];
    }
}

- (void)resetHealthReminderTimer {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self resetHealthReminderTimer]; });
        return;
    }
    [self.healthTracker resetAccumulation];
    [self scheduleHealthTimer];
}

- (void)snoozeHealthReminder {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self snoozeHealthReminder]; });
        return;
    }
    [self.healthTracker noteSnooze];
    [self scheduleHealthTimer];
}

- (void)showHealthReminderNow {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self showHealthReminderNow]; });
        return;
    }
    [self.healthBubble showAnchoredToButton:self.statusItem.button
                            intervalMinutes:self.store.healthReminderIntervalMinutes
                                  playSound:self.store.healthReminderSoundEnabled];
}

#pragma mark Menu actions

- (void)copyCityTime:(NSMenuItem *)sender {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self copyCityTime:sender]; });
        return;
    }
    id represented = sender.representedObject;
    if (![represented isKindOfClass:[NSString class]]) return;
    CityZone *city = [self.store cityWithId:(NSString *)represented];
    if (!city) return;
    NSDate *now = [NSDate date];
    NSString *text = [ClockFormatter formattedClipboardTextForCity:city
                                                              date:now
                                                         use24Hour:self.store.use24Hour
                                                       showSeconds:self.store.showSeconds];
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    [pasteboard setString:text forType:NSPasteboardTypeString];

    [self.flashTimer invalidate];
    self.flashTimer = nil;
    NSString *label = [city displayLabelUsingEnglish:self.store.useEnglishLabelInStatusBar];
    self.statusFlashText = [NSString stringWithFormat:@"已复制 %@", label ?: city.name ?: @""];
    [self updateStatusBarTitle];
    __weak typeof(self) weakSelf = self;
    self.flashTimer = [NSTimer scheduledTimerWithTimeInterval:1.4 repeats:NO block:^(NSTimer *t) {
        weakSelf.statusFlashText = nil;
        [weakSelf updateStatusBarTitle];
    }];
}

- (void)togglePinnedCity:(NSMenuItem *)sender {
    id represented = sender.representedObject;
    if (![represented isKindOfClass:[NSString class]]) return;
    [self.store togglePinnedCityId:(NSString *)represented];
    [self updateStatusBarTitle];
    [self rebuildMenu];
}

- (void)addCustomCityDialog {
    [NSApp activateIgnoringOtherApps:YES];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"新增自定义城市";
    alert.informativeText = @"请输入显示名称、菜单栏短标签以及有效的 IANA 时区 ID（例如 Europe/Paris、Asia/Hong_Kong、America/Vancouver）。";
    [alert addButtonWithTitle:@"添加"];
    [alert addButtonWithTitle:@"取消"];

    NSView *accessory = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 360, 156)];
    NSTextField *nameLabel = [NSTextField labelWithString:@"显示名称："];
    nameLabel.frame = NSMakeRect(0, 130, 100, 20);
    [accessory addSubview:nameLabel];
    NSTextField *nameField = [[NSTextField alloc] initWithFrame:NSMakeRect(104, 128, 236, 24)];
    nameField.placeholderString = @"例如：巴黎";
    [accessory addSubview:nameField];
    NSTextField *shortLabel = [NSTextField labelWithString:@"短标签："];
    shortLabel.frame = NSMakeRect(0, 96, 100, 20);
    [accessory addSubview:shortLabel];
    NSTextField *shortField = [[NSTextField alloc] initWithFrame:NSMakeRect(104, 94, 236, 24)];
    shortField.placeholderString = @"例如：巴（留空取首字）";
    [accessory addSubview:shortField];
    NSTextField *tzLabel = [NSTextField labelWithString:@"IANA 时区："];
    tzLabel.frame = NSMakeRect(0, 62, 100, 20);
    [accessory addSubview:tzLabel];
    NSTextField *tzField = [[NSTextField alloc] initWithFrame:NSMakeRect(104, 60, 236, 24)];
    tzField.placeholderString = @"例如：Europe/Paris";
    [accessory addSubview:tzField];
    NSButton *checkbox = [NSButton checkboxWithTitle:@"同时常驻显示在菜单栏" target:nil action:NULL];
    checkbox.frame = NSMakeRect(0, 24, 260, 20);
    checkbox.state = NSControlStateValueOn;
    [accessory addSubview:checkbox];
    alert.accessoryView = accessory;
    [alert.window setInitialFirstResponder:nameField];
    NSModalResponse response = [alert runModal];
    if (response != NSAlertFirstButtonReturn) return;

    NSString *name = [nameField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *shortValue = [shortField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *tzValue = [tzField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (name.length == 0) {
        NSAlert *errorAlert = [[NSAlert alloc] init];
        errorAlert.messageText = @"输入无效";
        errorAlert.informativeText = @"显示名称不能为空。";
        [errorAlert addButtonWithTitle:@"好"];
        [errorAlert runModal];
        return;
    }
    NSTimeZone *zone = tzValue.length > 0 ? [NSTimeZone timeZoneWithName:tzValue] : nil;
    if (!zone) {
        NSAlert *errorAlert = [[NSAlert alloc] init];
        errorAlert.messageText = @"输入无效";
        errorAlert.informativeText = [NSString stringWithFormat:@"无法识别的 IANA 时区 ID：“%@”。请检查拼写，例如 Europe/Paris 或 Asia/Seoul。", tzValue ?: @""];
        [errorAlert addButtonWithTitle:@"好"];
        [errorAlert runModal];
        return;
    }
    if (shortValue.length == 0) {
        NSRange firstRange = [name rangeOfComposedCharacterSequenceAtIndex:0];
        shortValue = [name substringWithRange:firstRange];
    }
    [self.store addCustomCityWithName:name shortLabel:shortValue timeZoneId:tzValue pinToBar:(checkbox.state == NSControlStateValueOn)];
    [self updateStatusBarTitle];
    [self rebuildMenu];
}

- (void)removeCustomCity:(NSMenuItem *)sender {
    id represented = sender.representedObject;
    if (![represented isKindOfClass:[NSString class]]) return;
    [self.store removeCustomCityId:(NSString *)represented];
    [self updateStatusBarTitle];
    [self rebuildMenu];
}

- (void)toggle24Hour {
    self.store.use24Hour = !self.store.use24Hour;
    [self refreshAll];
}

- (void)toggleShowDateInStatusBar {
    self.store.showDateInStatusBar = !self.store.showDateInStatusBar;
    [self updateStatusBarTitle];
    [self rebuildMenu];
}

- (void)toggleUseEnglishLabelInStatusBar {
    self.store.useEnglishLabelInStatusBar = !self.store.useEnglishLabelInStatusBar;
    [self updateStatusBarTitle];
    [self rebuildMenu];
}

- (void)toggleShowDate {
    self.store.showDateInMenu = !self.store.showDateInMenu;
    [self rebuildMenu];
}

- (void)toggleShowSeconds {
    self.store.showSeconds = !self.store.showSeconds;
    [self refreshAll];
}

- (void)toggleLaunchAtLogin {
    BOOL nowEnabled = [LaunchAgentManager isEnabled];
    if (![LaunchAgentManager setEnabled:!nowEnabled]) {
        [NSApp activateIgnoringOtherApps:YES];
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"无法更新开机启动设置";
        alert.informativeText = @"请检查 ~/Library/LaunchAgents 目录权限。";
        [alert addButtonWithTitle:@"好"];
        [alert runModal];
    }
    [self rebuildMenu];
}

- (void)toggleHealthReminderEnabled {
    self.store.healthReminderEnabled = !self.store.healthReminderEnabled;
    if (self.store.healthReminderEnabled) {
        [self resetHealthReminderTimer];
    } else {
        [self stopHealthTimer];
        [self.healthBubble dismiss];
    }
    [self rebuildMenu];
}

- (void)selectHealthInterval:(NSMenuItem *)sender {
    NSInteger minutes = sender.tag;
    if (![HealthReminderScheduler isValidIntervalMinutes:minutes]) return;
    self.store.healthReminderIntervalMinutes = minutes;
    if (self.store.healthReminderEnabled) {
        [self resetHealthReminderTimer];
    }
    [self rebuildMenu];
}

- (void)promptCustomHealthInterval {
    [NSApp activateIgnoringOtherApps:YES];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"自定义健康提醒间隔";
    alert.informativeText = @"请输入提醒间隔分钟数（1～360 的整数）。";
    [alert addButtonWithTitle:@"确定"];
    [alert addButtonWithTitle:@"取消"];
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 220, 24)];
    field.stringValue = [NSString stringWithFormat:@"%ld", (long)self.store.healthReminderIntervalMinutes];
    alert.accessoryView = field;
    [alert.window setInitialFirstResponder:field];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    NSString *text = [field.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSScanner *scanner = [NSScanner scannerWithString:text];
    NSInteger value = 0;
    if (text.length == 0 || ![scanner scanInteger:&value] || !scanner.isAtEnd || ![HealthReminderScheduler isValidIntervalMinutes:value]) {
        NSAlert *errorAlert = [[NSAlert alloc] init];
        errorAlert.messageText = @"输入无效";
        errorAlert.informativeText = @"请输入 1～360 之间的整数分钟数。";
        [errorAlert addButtonWithTitle:@"好"];
        [errorAlert runModal];
        return;
    }
    self.store.healthReminderIntervalMinutes = value;
    if (self.store.healthReminderEnabled) {
        [self resetHealthReminderTimer];
    }
    [self rebuildMenu];
}

- (void)toggleHealthReminderSound {
    self.store.healthReminderSoundEnabled = !self.store.healthReminderSoundEnabled;
    [self rebuildMenu];
}

- (void)quitApp {
    [NSApp terminate:nil];
}

@end

#pragma mark - main

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--self-test") == 0) {
                NSDictionary *defaults = [SettingsStore defaultValues];
                id enabled = defaults[@"healthReminderEnabled"];
                id interval = defaults[@"healthReminderIntervalMinutes"];
                id sound = defaults[@"healthReminderSoundEnabled"];
                BOOL defaultsOK = [enabled respondsToSelector:@selector(boolValue)] && [enabled boolValue] &&
                                  [interval respondsToSelector:@selector(integerValue)] && [interval integerValue] == 45 &&
                                  [sound respondsToSelector:@selector(boolValue)] && ![sound boolValue];
                if (!defaultsOK) {
                    fwrite("SELF_TEST_DEFAULTS_FAILED\n", 1, 26, stderr);
                    return 1;
                }
                return [ClockFormatter runSelfTest];
            }
        }

        // Single-instance guard (same as v1.0.1): if another process with the
        // same bundle identifier is already running, exit quietly.
        NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
        if (bundleIdentifier.length > 0) {
            pid_t myPID = getpid();
            for (NSRunningApplication *app in [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleIdentifier]) {
                if (app.processIdentifier != myPID) {
                    return 0;
                }
            }
        }

        NSApplication *application = [NSApplication sharedApplication];
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        AppDelegate *delegate = [[AppDelegate alloc] init];
        application.delegate = delegate;
        [application run];
    }
    return 0;
}

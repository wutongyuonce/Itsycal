#import <AppKit/AppKit.h>
#import "EventCenter.h"
#import "WeekSnapshot.h"
#import "Itsycal-Swift.h"

// Exercise the real grouping and week-interval code with an in-memory store.
// No permission prompt or personal calendar query occurs, and no snapshot is written.
@implementation WidgetReloader
+ (void)reload {}
@end

@interface MemoryStore : EKEventStore
@property NSArray<EKEvent *> *fixtures;
@property NSDate *queryStart;
@property NSDate *queryEnd;
@property NSMutableDictionary<NSString *, EKEvent *> *savedEvents;
@property NSMutableDictionary<NSString *, EKReminder *> *savedReminders;
@property NSMutableDictionary<NSString *, EKCalendar *> *calendarsByID;
@property NSInteger commitCount;
@property BOOL failOnCommit;
@property BOOL didReset;
@property NSInteger stageCount;
@property NSInteger failOnStage;
@property NSDictionary<NSString *, EKEvent *> *committedEvents;
@property NSDictionary<NSString *, EKReminder *> *committedReminders;
@property EKEvent *eventLookupOverride;
@end
@implementation MemoryStore
- (instancetype)init {
    self = [super init];
    if (self) {
        _savedEvents = [NSMutableDictionary new];
        _savedReminders = [NSMutableDictionary new];
        _calendarsByID = [NSMutableDictionary new];
        _committedEvents = @{};
        _committedReminders = @{};
    }
    return self;
}
- (NSPredicate *)predicateForEventsWithStartDate:(NSDate *)start endDate:(NSDate *)end calendars:(NSArray *)calendars {
    self.queryStart = start;
    self.queryEnd = end;
    return [NSPredicate predicateWithValue:YES];
}
- (NSArray<EKEvent *> *)eventsMatchingPredicate:(NSPredicate *)predicate {
    NSMutableArray *result = [NSMutableArray new];
    NSArray *events = [self.fixtures ?: @[] arrayByAddingObjectsFromArray:self.savedEvents.allValues];
    for (EKEvent *event in [NSOrderedSet orderedSetWithArray:events]) {
        if ([event.startDate compare:self.queryEnd] == NSOrderedAscending &&
            [event.endDate compare:self.queryStart] != NSOrderedAscending) [result addObject:event];
    }
    return result;
}
- (EKCalendar *)calendarWithIdentifier:(NSString *)identifier {
    return self.calendarsByID[identifier];
}
- (EKEvent *)eventWithIdentifier:(NSString *)identifier {
    return self.eventLookupOverride ?: self.savedEvents[identifier];
}
- (EKCalendarItem *)calendarItemWithIdentifier:(NSString *)identifier {
    return self.savedReminders[identifier] ?: self.savedEvents[identifier];
}
- (BOOL)stageWithError:(NSError **)error {
    self.stageCount += 1;
    if (self.failOnStage == self.stageCount) {
        if (error) *error = [NSError errorWithDomain:@"TestStageError" code:1 userInfo:nil];
        return NO;
    }
    return YES;
}
- (id)fetchRemindersMatchingPredicate:(NSPredicate *)predicate completion:(void (^)(NSArray<EKReminder *> *))completion {
    completion(self.savedReminders.allValues);
    return nil;
}
- (BOOL)saveEvent:(EKEvent *)event span:(EKSpan)span commit:(BOOL)commit error:(NSError **)error {
    if (![self stageWithError:error]) return NO;
    NSString *key = event.eventIdentifier ?: event.calendarItemIdentifier;
    self.savedEvents[key] = event;
    if (commit) return [self commit:error];
    return YES;
}
- (BOOL)removeEvent:(EKEvent *)event span:(EKSpan)span commit:(BOOL)commit error:(NSError **)error {
    if (![self stageWithError:error]) return NO;
    NSString *key = event.eventIdentifier ?: event.calendarItemIdentifier;
    if (key) [self.savedEvents removeObjectForKey:key];
    if (commit) return [self commit:error];
    return YES;
}
- (BOOL)saveReminder:(EKReminder *)reminder commit:(BOOL)commit error:(NSError **)error {
    if (![self stageWithError:error]) return NO;
    self.savedReminders[reminder.calendarItemIdentifier] = reminder;
    if (commit) return [self commit:error];
    return YES;
}
- (BOOL)removeReminder:(EKReminder *)reminder commit:(BOOL)commit error:(NSError **)error {
    if (![self stageWithError:error]) return NO;
    if (reminder.calendarItemIdentifier) [self.savedReminders removeObjectForKey:reminder.calendarItemIdentifier];
    if (commit) return [self commit:error];
    return YES;
}
- (BOOL)commit:(NSError **)error {
    if (self.failOnCommit) {
        if (error) *error = [NSError errorWithDomain:@"TestError" code:1 userInfo:nil];
        return NO;
    }
    self.commitCount += 1;
    self.committedEvents = [self.savedEvents copy];
    self.committedReminders = [self.savedReminders copy];
    return YES;
}
- (void)reset {
    self.didReset = YES;
    [self.savedEvents setDictionary:self.committedEvents];
    [self.savedReminders setDictionary:self.committedReminders];
}
@end

@interface TestEventCenter : EventCenter
@property BOOL deniedEventAccess;
@property BOOL grantedReminders;
@end
@implementation TestEventCenter
- (BOOL)calendarAccessGranted { return !self.deniedEventAccess; }
- (EKAuthorizationStatus)remindersAuthorizationStatus { return self.grantedReminders ? EKAuthorizationStatusFullAccess : EKAuthorizationStatusDenied; }
- (void)refetchAll {} // Transaction checks never query a real store or publish a snapshot.
@end

@interface EventCenter (Check)
- (BOOL)_fetchEventsWithStartDate:(MoDate)start endDate:(MoDate)end refetch:(BOOL)refetch;
- (EKEvent *)eventWithIdentifier:(NSString *)identifier startDate:(NSDate *)startDate;
+ (NSDateComponents *)reminderDateComponentsForDate:(NSDate *)date hasTime:(BOOL)hasTime;
- (BOOL)hasWritableCalendarForEntityType:(EKEntityType)entityType;
@end

static void EditItem(EventCenter *center, EKCalendarItem *item, void (^changes)(EKCalendarItem *), NSUndoManager *undo) {
    undo.groupsByEvent = NO;
    [undo beginUndoGrouping];
    NSError *error = nil;
    BOOL saved = [center updateItem:item span:EKSpanThisEvent changes:changes undoManager:undo error:&error];
    [undo endUndoGrouping];
    NSCAssert(saved && !error, @"Synthetic edit must succeed");
}

static EKRecurrenceRule *RuleWithFrequency(EKCalendarItem *item, EKRecurrenceFrequency frequency) {
    for (EKRecurrenceRule *rule in item.recurrenceRules) if (rule.frequency == frequency) return rule;
    return nil;
}

static void CheckOccurrenceLookup(EventCenter *center, MemoryStore *store, EKCalendar *calendar, NSDate *start) {
    EKEvent *first = [center newEvent]; first.calendar = calendar; first.title = @"Same title";
    first.startDate = start; first.endDate = [start dateByAddingTimeInterval:3600];
    EKEvent *later = [center newEvent]; later.calendar = calendar; later.title = first.title;
    later.startDate = [start dateByAddingTimeInterval:86400]; later.endDate = [later.startDate dateByAddingTimeInterval:3600];
    store.fixtures = @[first, later];
    store.eventLookupOverride = first; // Identifier lookup alone can return the series' first occurrence.
    NSString *identifier = later.calendarItemIdentifier;
    NSCAssert([center eventWithIdentifier:identifier startDate:later.startDate] == later, @"Occurrence lookup must find the requested date, not trust first-occurrence lookup");
    NSCAssert([center eventWithIdentifier:identifier startDate:first.startDate] == nil, @"Wrong occurrence date must fail even when the ID lookup returns an event");
    NSCAssert([center eventWithIdentifier:@"missing" startDate:later.startDate] == nil, @"Missing ID must never resolve to a same-title event");
    store.eventLookupOverride = nil; store.fixtures = @[];

    NSDateComponents *timedComp = [EventCenter reminderDateComponentsForDate:later.startDate hasTime:YES];
    NSDateComponents *dateOnlyComp = [EventCenter reminderDateComponentsForDate:later.startDate hasTime:NO];
    NSCAssert(timedComp.year == 2026 && [timedComp.calendar.calendarIdentifier isEqualToString:NSCalendarIdentifierGregorian] && timedComp.timeZone != nil,
              @"Timed reminder components must always use Gregorian year and local timeZone");
    NSCAssert(dateOnlyComp.year == 2026 && dateOnlyComp.hour == NSDateComponentUndefined && dateOnlyComp.timeZone == nil,
              @"Date-only reminder components must use Gregorian year and omit hour/timeZone");
    EKReminder *rem = [center newReminder];
    rem.dueDateComponents = timedComp;
    BOOL hasTime = NO;
    NSCAssert([DueDateForReminder(rem, &hasTime, NULL) isEqualToDate:later.startDate] && hasTime,
              @"Gregorian reminder components must round-trip through DueDateForReminder");
}

static void CheckEditingTransactions(EventCenter *center, MemoryStore *store, EKCalendar *calendar, NSCalendar *cal, NSDate *start) {
    EKEvent *event = [center newEvent];
    event.calendar = calendar; event.title = @"Owned state";
    event.allDay = YES; event.startDate = start; event.endDate = [start dateByAddingTimeInterval:86400];
    NSDate *oldEnd = event.endDate;
    NSUndoManager *undo = [NSUndoManager new];
    NSInteger commits = store.commitCount;
    EditItem(center, event, ^(EKCalendarItem *item) {
        ((EKEvent *)item).endDate = [oldEnd dateByAddingTimeInterval:86400];
    }, undo);
    NSCAssert(store.commitCount == commits + 1, @"Extending an all-day event is a real save, even with the same start day");
    [undo undo];
    NSCAssert([event.endDate isEqual:oldEnd], @"Undo must restore all-day duration");
    [undo redo];
    NSCAssert([event.endDate isEqual:[oldEnd dateByAddingTimeInterval:86400]], @"Redo must restore the longer duration");

    EKRecurrenceRule *counted = [[EKRecurrenceRule alloc] initRecurrenceWithFrequency:EKRecurrenceFrequencyWeekly interval:1
        daysOfTheWeek:@[[EKRecurrenceDayOfWeek dayOfWeek:EKWeekdayMonday], [EKRecurrenceDayOfWeek dayOfWeek:EKWeekdayFriday]]
        daysOfTheMonth:nil monthsOfTheYear:nil weeksOfTheYear:nil daysOfTheYear:nil setPositions:nil
        end:[EKRecurrenceEnd recurrenceEndWithOccurrenceCount:5]];
    EKRecurrenceRule *secondRule = [[EKRecurrenceRule alloc] initRecurrenceWithFrequency:EKRecurrenceFrequencyYearly interval:2 end:nil];
    event.recurrenceRules = @[counted, secondRule];
    NSCAssert(event.recurrenceRules.count == 2 && RuleWithFrequency(event, EKRecurrenceFrequencyWeekly).recurrenceEnd.occurrenceCount == 5,
              @"Custom recurrence fixture must retain its rules before editing");
    EKAlarm *absolute = [EKAlarm alarmWithAbsoluteDate:[start dateByAddingTimeInterval:-1234]];
    absolute.soundName = @"Glass";
    EKAlarm *geo = [EKAlarm alarmWithRelativeOffset:-1020];
    geo.structuredLocation = [EKStructuredLocation locationWithTitle:@"Office"];
    geo.structuredLocation.geoLocation = [[CLLocation alloc] initWithLatitude:31.2 longitude:121.5];
    geo.structuredLocation.radius = 150;
    geo.proximity = EKAlarmProximityEnter;
    event.alarms = @[absolute, geo];
    NSCAssert([absolute.soundName isEqual:@"Glass"] && geo.structuredLocation.radius == 150 && geo.proximity == EKAlarmProximityEnter,
              @"Alarm fixtures must retain their fields: sound=%@ location=%@ proximity=%ld", absolute.soundName, geo.structuredLocation, (long)geo.proximity);
    event.structuredLocation = [geo.structuredLocation copy];
    undo = [NSUndoManager new];
    EditItem(center, event, ^(EKCalendarItem *item) { item.title = @"Changed title"; }, undo);
    [undo undo];
    NSCAssert(event.recurrenceRules.count == 2 && RuleWithFrequency(event, EKRecurrenceFrequencyWeekly).recurrenceEnd.occurrenceCount == 5,
              @"Undoing a title change must preserve every custom recurrence rule");
    EKAlarm *restoredAbsolute = nil, *restoredGeo = nil;
    for (EKAlarm *alarm in event.alarms) {
        if (alarm.absoluteDate) restoredAbsolute = alarm;
        if (alarm.structuredLocation) restoredGeo = alarm;
    }
    NSCAssert([restoredAbsolute.absoluteDate isEqual:absolute.absoluteDate] &&
              [restoredAbsolute.soundName isEqual:@"Glass"] && restoredGeo.structuredLocation.radius == 150 &&
              restoredGeo.proximity == EKAlarmProximityEnter && event.structuredLocation.geoLocation != nil,
              @"Undo must retain alarm fields: sound=%@ geo=%@ proximity=%ld absolute=%@ expected=%@", restoredAbsolute.soundName, restoredGeo.structuredLocation, (long)restoredGeo.proximity, restoredAbsolute.absoluteDate, absolute.absoluteDate);

    commits = store.commitCount;
    undo = [NSUndoManager new];
    EditItem(center, event, ^(EKCalendarItem *item) {
        item.recurrenceRules = @[[[EKRecurrenceRule alloc] initRecurrenceWithFrequency:EKRecurrenceFrequencyWeekly interval:1
            daysOfTheWeek:counted.daysOfTheWeek daysOfTheMonth:nil monthsOfTheYear:nil weeksOfTheYear:nil daysOfTheYear:nil
            setPositions:nil end:[EKRecurrenceEnd recurrenceEndWithOccurrenceCount:8]], secondRule];
    }, undo);
    NSCAssert(store.commitCount == commits + 1, @"Changing only the recurrence count must save");
    [undo undo];
    NSCAssert(RuleWithFrequency(event, EKRecurrenceFrequencyWeekly).recurrenceEnd.occurrenceCount == 5, @"Undo must restore recurrence count");
    commits = store.commitCount;
    NSUndoManager *noop = [NSUndoManager new];
    NSError *noopError = nil;
    BOOL noopSaved = [center updateItem:event span:EKSpanThisEvent changes:^(EKCalendarItem *item) {
        item.alarms = item.alarms.reverseObjectEnumerator.allObjects;
        item.recurrenceRules = [[NSArray alloc] initWithArray:item.recurrenceRules copyItems:YES];
    } undoManager:noop error:&noopError];
    NSCAssert(noopSaved && !noopError && store.commitCount == commits && !noop.canUndo, @"Reordered alarms and equivalent rule copies must remain a no-op");

    NSArray<void (^)(EKEvent *)> *externalChanges = @[
        ^(EKEvent *e) { e.notes = @"External notes"; },
        ^(EKEvent *e) { e.URL = [NSURL URLWithString:@"https://example.org/changed"]; },
        ^(EKEvent *e) { e.endDate = [e.endDate dateByAddingTimeInterval:86400]; },
        ^(EKEvent *e) { e.alarms = @[[EKAlarm alarmWithAbsoluteDate:start]]; },
        ^(EKEvent *e) { e.recurrenceRules = @[secondRule]; },
        ^(EKEvent *e) { EKStructuredLocation *loc = [e.structuredLocation copy]; loc.radius += 10; e.structuredLocation = loc; }
    ];
    for (void (^externalChange)(EKEvent *) in externalChanges) {
        undo = [NSUndoManager new];
        EditItem(center, event, ^(EKCalendarItem *item) { item.title = [item.title stringByAppendingString:@" edited"]; }, undo);
        NSString *savedTitle = event.title;
        externalChange(event);
        commits = store.commitCount;
        [undo undo];
        NSCAssert(store.commitCount == commits && [event.title isEqual:savedTitle], @"Undo must not overwrite externally changed owned fields");
    }

    EKReminder *reminder = [center newReminder];
    reminder.calendar = calendar; reminder.title = @"Completed reminder"; reminder.location = @"Office";
    reminder.timeZone = cal.timeZone;
    reminder.dueDateComponents = [cal components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:start];
    reminder.dueDateComponents.calendar = cal;
    reminder.startDateComponents = [reminder.dueDateComponents copy];
    reminder.priority = 3; reminder.completed = YES; reminder.completionDate = [start dateByAddingTimeInterval:-300];
    reminder.alarms = @[geo]; reminder.recurrenceRules = @[counted, secondRule];
    undo = [NSUndoManager new]; undo.groupsByEvent = NO;
    [undo beginUndoGrouping];
    NSError *error = nil;
    NSCAssert([center applyBatchChangesWithAddedEvents:@[] addedReminders:@[] deletedEvents:@[] deletedEventSpans:@[]
        deletedReminders:@[reminder] undoManager:undo error:&error], @"Delete reminder fixture");
    [undo endUndoGrouping];
    [undo undo];
    EKReminder *restored = nil;
    for (EKReminder *candidate in store.savedReminders.allValues) if ([candidate.title isEqual:reminder.title]) restored = candidate;
    NSCAssert(restored.isCompleted && [restored.completionDate isEqual:reminder.completionDate] && [restored.location isEqual:@"Office"] &&
              restored.priority == 3 && restored.recurrenceRules.count == 2 && restored.alarms.firstObject.structuredLocation.radius == 150,
              @"Deletion undo must restore completion, location, priority, custom rules and geofence alarms");

    // A mixed redo must validate every restored target before staging additions or deletions.
    for (NSInteger missing = 0; missing < 4; missing++) {
        EKEvent *deletedEvent = [center newEvent];
        deletedEvent.calendar = calendar; deletedEvent.title = @"Redo target";
        deletedEvent.startDate = start; deletedEvent.endDate = [start dateByAddingTimeInterval:3600];
        EKReminder *deletedReminder = [center newReminder];
        deletedReminder.calendar = calendar; deletedReminder.title = @"Redo reminder";
        EKEvent *addedEvent = [center newEvent];
        addedEvent.calendar = calendar; addedEvent.title = @"Redo addition";
        addedEvent.startDate = start; addedEvent.endDate = deletedEvent.endDate;
        undo = [NSUndoManager new]; undo.groupsByEvent = NO;
        [undo beginUndoGrouping];
        NSCAssert([center applyBatchChangesWithAddedEvents:@[addedEvent] addedReminders:@[] deletedEvents:@[deletedEvent]
            deletedEventSpans:@[@(EKSpanThisEvent)] deletedReminders:@[deletedReminder] undoManager:undo error:&error], @"Mixed batch fixture");
        [undo endUndoGrouping];
        [undo undo];
        EKEvent *restoredEvent = nil;
        EKReminder *restoredReminder = nil;
        for (EKEvent *e in store.savedEvents.allValues) if ([e.title isEqual:@"Redo target"]) restoredEvent = e;
        for (EKReminder *r in store.savedReminders.allValues) if ([r.title isEqual:@"Redo reminder"]) restoredReminder = r;
        if (missing == 0) restoredEvent.notes = @"External edit";
        if (missing == 1) [store.savedEvents removeObjectForKey:restoredEvent.calendarItemIdentifier];
        if (missing == 2) restoredReminder.location = @"External edit";
        if (missing == 3) [store.savedReminders removeObjectForKey:restoredReminder.calendarItemIdentifier];
        commits = store.commitCount;
        NSInteger stages = store.stageCount;
        NSUInteger eventCount = store.savedEvents.count, reminderCount = store.savedReminders.count;
        [undo redo];
        NSCAssert(store.commitCount == commits && store.stageCount == stages && store.savedEvents.count == eventCount &&
                  store.savedReminders.count == reminderCount, @"Changed or missing restored targets must abort the whole redo before staging");
        [store.savedEvents removeObjectForKey:restoredEvent.calendarItemIdentifier];
        [store.savedReminders removeObjectForKey:restoredReminder.calendarItemIdentifier];
    }

    NSUInteger eventCount = store.savedEvents.count;
    EKEvent *first = [center newEvent]; first.calendar = calendar; first.title = @"Staged first";
    first.startDate = start; first.endDate = [start dateByAddingTimeInterval:3600];
    EKEvent *second = [center newEvent]; second.calendar = calendar; second.title = @"Staged failure";
    second.startDate = start; second.endDate = first.endDate;
    [store commit:NULL]; // The external fixture edits above are now the fake store's durable baseline.
    store.failOnStage = store.stageCount + 2; store.didReset = NO;
    BOOL staged = [center applyBatchChangesWithAddedEvents:@[first, second] addedReminders:@[] deletedEvents:@[] deletedEventSpans:@[]
        deletedReminders:@[] undoManager:nil error:&error];
    NSCAssert(!staged && store.didReset && store.savedEvents.count == eventCount,
        @"A staged save failure must discard the earlier staged addition without deleting committed items");
    store.failOnStage = 0;
}

int main(void) {
    @autoreleasepool {
        NSCalendar *cal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
        cal.timeZone = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
        // October 2026 starts on a Thursday; November ends on a Monday.
        NSDate *thursday = [cal dateWithEra:1 year:2026 month:10 day:22 hour:12 minute:0 second:0 nanosecond:0];
        NSDate *(^dayStart)(NSInteger, NSInteger) = ^NSDate *(NSInteger month, NSInteger day) {
            return [cal dateWithEra:1 year:2026 month:month day:day hour:0 minute:0 second:0 nanosecond:0];
        };
        NSDateInterval *wednesday = WeekSnapshotInterval(thursday, 3);
        NSCAssert([wednesday.startDate isEqualToDate:dayStart(9, 30)], @"Grid starts on the Wednesday on or before Oct 1");
        NSCAssert([wednesday.endDate isEqualToDate:dayStart(12, 2)], @"Grid ends after the week containing Nov 30");
        NSDateInterval *sunday = WeekSnapshotInterval(thursday, 0);
        NSCAssert([sunday.startDate isEqualToDate:dayStart(9, 27)], @"Sunday start must follow the app preference");
        NSCAssert([sunday.endDate isEqualToDate:dayStart(12, 6)], @"Sunday grid ends after the week containing Nov 30");

        NSDate *(^date)(NSInteger, NSInteger) = ^NSDate *(NSInteger day, NSInteger hour) {
            return [cal dateWithEra:1 year:2026 month:10 day:day hour:hour minute:0 second:0 nanosecond:0];
        };
        MemoryStore *store = [MemoryStore new];
        EKCalendar *calendar = [EKCalendar calendarForEntityType:EKEntityTypeEvent eventStore:store];
        EKEvent *(^event)(NSString *, NSDate *, NSDate *) = ^EKEvent *(NSString *title, NSDate *start, NSDate *end) {
            EKEvent *e = [EKEvent eventWithEventStore:store];
            e.calendar = calendar; e.title = title; e.startDate = start; e.endDate = end;
            return e;
        };
        EKEvent *overnight = event(@"Overnight", date(20, 22), date(21, 2));
        EKEvent *midnight = event(@"Midnight end", date(21, 22), date(22, 0));
        EKEvent *point = event(@"Point at midnight", date(23, 0), date(23, 0));
        EKEvent *last = event(@"Last uncovered day", date(25, 15), date(25, 16));
        store.fixtures = @[overnight, midnight, point, last];

        EventCenter *center = [TestEventCenter new]; // Deliberately bypass access-request initializer.
        [center setValue:store forKey:@"store"];
        [center setValue:cal forKey:@"cal"];
        [center setValue:[NSMutableDictionary new] forKey:@"eventsForDate"];
        [center setValue:[NSMutableIndexSet new] forKey:@"previouslyFetchedDates"];
        [center setValue:dispatch_queue_create("test.work", DISPATCH_QUEUE_SERIAL) forKey:@"queueWork"];
        [center setValue:dispatch_queue_create("test.isol", DISPATCH_QUEUE_SERIAL) forKey:@"queueIsol"];
        [center setValue:dispatch_queue_create("test.calendars", DISPATCH_QUEUE_SERIAL) forKey:@"queueIsol2"];
        CalendarInfo *info = [CalendarInfo new]; info.calendar = calendar;
        store.calendarsByID[calendar.calendarIdentifier] = calendar;
        [center setValue:@[info] forKey:@"sourcesAndCalendars"];
        // Cache the tail first, then request a range whose head is missing:
        // the last missing day (21st) must still be queried.
        [center _fetchEventsWithStartDate:MakeDate(2026, 9, 22) endDate:MakeDate(2026, 9, 30) refetch:NO];
        [center _fetchEventsWithStartDate:MakeDate(2026, 9, 19) endDate:MakeDate(2026, 9, 26) refetch:NO];
        NSCAssert(![center _fetchEventsWithStartDate:MakeDate(2026, 9, 20) endDate:MakeDate(2026, 9, 26) refetch:NO],
                  @"A fully cached range must not query or republish");
        NSDictionary *grouped = [center valueForKey:@"eventsForDate"];
        NSCAssert([grouped[date(20, 0)] count] == 1, @"Overnight event starts Tuesday");
        NSCAssert([grouped[date(21, 0)] count] == 2, @"Last missing day before a cached range must be fetched");
        NSCAssert(grouped[date(22, 0)] == nil, @"Midnight end must not occupy Thursday");
        NSCAssert([grouped[date(23, 0)] count] == 1, @"Zero-duration midnight event must be retained");
        NSCAssert([grouped[date(25, 0)] count] == 1, @"Re-queried cached days are replaced, not duplicated");

        // Batch save events + reminders with atomic commit and single Undo/Redo.
        NSUndoManager *undoManager = [NSUndoManager new];
        undoManager.groupsByEvent = NO;
        EKEvent *batchEvent1 = event(@"AI Review 1", date(26, 14), date(26, 15));
        EKEvent *batchEvent2 = event(@"AI Review 2", date(27, 14), date(27, 15));
        EKReminder *batchReminder = [center newReminder];
        batchReminder.calendar = calendar;
        batchReminder.title = @"Prepare slides";
        NSDateComponents *dueComp = [cal components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay | NSCalendarUnitHour | NSCalendarUnitMinute fromDate:date(26, 10)];
        dueComp.calendar = cal;
        batchReminder.dueDateComponents = dueComp;

        [undoManager beginUndoGrouping];
        NSError *saveError = nil;
        BOOL saved = [center applyBatchChangesWithAddedEvents:@[batchEvent1, batchEvent2]
                                               addedReminders:@[batchReminder]
                                                deletedEvents:@[]
                                            deletedEventSpans:@[]
                                             deletedReminders:@[]
                                                  undoManager:undoManager
                                                        error:&saveError];
        [undoManager endUndoGrouping];
        NSCAssert(saved && saveError == nil, @"Batch save must succeed");
        NSCAssert(store.commitCount == 1, @"Batch save must commit once atomically");
        NSCAssert(store.savedEvents.count == 2 && store.savedReminders.count == 1, @"All batch items must be stored");

        [undoManager undo];
        NSCAssert(store.savedEvents.count == 0 && store.savedReminders.count == 0, @"Single undo must remove all batch events and reminders");
        NSCAssert(store.commitCount == 2, @"Batch undo must commit once atomically");

        [undoManager redo];
        NSCAssert(store.savedEvents.count == 2 && store.savedReminders.count == 1, @"Single redo must recreate all batch events and reminders");
        NSCAssert(store.commitCount == 3, @"Batch redo must commit once atomically");

        // Batch delete + undo/redo restoration.
        EKEvent *existingToDelete = store.savedEvents.allValues.firstObject;
        EKReminder *existingRemToDelete = store.savedReminders.allValues.firstObject;
        [undoManager beginUndoGrouping];
        BOOL deleted = [center applyBatchChangesWithAddedEvents:@[]
                                                 addedReminders:@[]
                                                  deletedEvents:@[existingToDelete]
                                              deletedEventSpans:@[@(EKSpanThisEvent)]
                                               deletedReminders:@[existingRemToDelete]
                                                    undoManager:undoManager
                                                          error:&saveError];
        [undoManager endUndoGrouping];
        NSCAssert(deleted && store.savedEvents.count == 1 && store.savedReminders.count == 0, @"Batch delete must remove target event and reminder");

        [undoManager undo];
        NSCAssert(store.savedEvents.count == 2 && store.savedReminders.count == 1, @"Undo of batch delete must restore deleted event and reminder");

        [undoManager redo];
        NSCAssert(store.savedEvents.count == 1 && store.savedReminders.count == 0, @"Redo of batch delete must delete restored items again");

        // Edit existing event + undo/redo restoration.
        EKEvent *editableEvent = store.savedEvents.allValues.firstObject;
        NSString *originalTitle = editableEvent.title;
        [undoManager beginUndoGrouping];
        BOOL updated = [center updateItem:editableEvent span:EKSpanThisEvent changes:^(EKCalendarItem *target) {
            target.title = @"Updated Title";
        } undoManager:undoManager error:&saveError];
        [undoManager endUndoGrouping];
        NSCAssert(updated && [editableEvent.title isEqualToString:@"Updated Title"], @"updateItem must modify event title");

        [undoManager undo];
        NSCAssert([editableEvent.title isEqualToString:originalTitle], @"Undo of updateItem must restore previous title");

        [undoManager redo];
        NSCAssert([editableEvent.title isEqualToString:@"Updated Title"], @"Redo of updateItem must reapply updated title");

        // No-op edit (unchanged fields) must not commit or register an undo action.
        NSUndoManager *noopUndoManager = [NSUndoManager new];
        NSInteger commitsBeforeNoop = store.commitCount;
        BOOL noopUpdated = [center updateItem:editableEvent span:EKSpanThisEvent changes:^(EKCalendarItem *target) {
            target.title = @"Updated Title";
        } undoManager:noopUndoManager error:&saveError];
        NSCAssert(noopUpdated && store.commitCount == commitsBeforeNoop && !noopUndoManager.canUndo,
                  @"No-op updateItem must not commit or push an undo entry");

        CheckOccurrenceLookup(center, store, calendar, date(28, 0));
        CheckEditingTransactions(center, store, calendar, cal, date(28, 0));

        // Failed commit rolls back via store reset.
        store.failOnCommit = YES;
        store.didReset = NO;
        EKEvent *failEvent = event(@"Should Rollback", date(28, 9), date(28, 10));
        BOOL failedSave = [center applyBatchChangesWithAddedEvents:@[failEvent]
                                                    addedReminders:@[]
                                                     deletedEvents:@[]
                                                 deletedEventSpans:@[]
                                                  deletedReminders:@[]
                                                       undoManager:undoManager
                                                             error:&saveError];
        NSCAssert(!failedSave && store.didReset, @"Failed batch commit must reset uncommitted changes");

        puts("EventCenter checks passed: snapshot interval, partial-cache range, cross-midnight, zero-duration, and batch save/undo/redo");
    }
}

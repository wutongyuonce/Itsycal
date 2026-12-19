#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
check_dir=$(mktemp -d /tmp/itsycal-week-check.XXXXXX)
trap 'rm -rf "$check_dir"' EXIT
swiftc -typecheck ItsycalWidgets/*.swift
swiftc ItsycalWidgets/WeekModel.swift ItsycalWidgets/WeekPreview.swift \
  ItsycalWidgets/WeekIntent.swift ItsycalWidgets/WidgetChrome.swift \
  ItsycalWidgets/WeekView.swift ItsycalWidgets/MonthView.swift Tests/WidgetDimmingCheck.swift -o "$check_dir/dimming"
"$check_dir/dimming"
swiftc ItsycalWidgets/WeekModel.swift ItsycalWidgets/WeekPreview.swift Tests/WeekModelCheck.swift -o "$check_dir/model"
"$check_dir/model"
swiftc Itsycal/AIAssistant.swift Itsycal/AIAssistantViews.swift Tests/AIAssistantCheck.swift -o "$check_dir/ai"
"$check_dir/ai"
swiftc Itsycal/AIAssistant.swift ItsycalMobile/DayItems.swift ItsycalMobile/MobileCalendarModel.swift Tests/MobileCalendarCheck.swift -o "$check_dir/mobile"
"$check_dir/mobile"
swiftc -parse-as-library Itsycal/AIAssistant.swift ItsycalMobile/EventKitHelpers.swift ItsycalMobile/DayItems.swift ItsycalMobile/MobileCalendarModel.swift ItsycalMobile/MobileEventStore.swift Tests/MobileEventStoreCheck.swift -o "$check_dir/mobile-store"
"$check_dir/mobile-store"
swiftc ItsycalWidgets/WeekModel.swift ItsycalMobile/DayItems.swift ItsycalMobileWidgets/WidgetSnapshotBuilder.swift Tests/MobileWidgetCheck.swift -o "$check_dir/mobile-widget"
"$check_dir/mobile-widget"
clang -fobjc-arc -fmodules -I Tests/Stubs -I Itsycal -I Itsycal/MoCode \
  Itsycal/EventCenter.m Itsycal/ReminderRecurrence.m Itsycal/WeekSnapshot.m Itsycal/Itsycal.m Itsycal/MoCode/MoDate.m Tests/EventCenterCheck.m \
  -framework AppKit -framework EventKit -o "$check_dir/events"
python3 Tests/install-check.py
TZ=Asia/Shanghai "$check_dir/events" # Expected dates are written in +08:00.

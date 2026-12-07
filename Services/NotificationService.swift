import BackgroundTasks
import Foundation
import SwiftData
import UserNotifications

final class NotificationService {
    static let shared = NotificationService()
    private init() {}

    /// iOS hard limit for pending local notifications.
    static let pendingLimit = 64
    /// Desired daily-digest horizon (one-shot per day). Clamped by remaining budget.
    static let preferredDigestDays = 45
    /// Minimum digest days we try to keep when personal reminders compete for slots.
    static let minimumDigestDays = 14
    static let bgRefreshTaskIdentifier = "com.personal.Slavime.refresh-notifications"

    private let digestPrefix = "daily-digest-"
    private let onetimeMarker = "-onetime-"

    // MARK: – Permission

    enum AuthorizationIssue: Equatable {
        case denied
        case ephemeral
        case alertsDisabled
    }

    func requestPermission() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional: return true
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        default: return false
        }
    }

    /// Why alerts may not show — used for home banner / Settings.
    func authorizationIssue() async -> AuthorizationIssue? {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .denied:
            return .denied
        case .ephemeral:
            return .ephemeral
        case .authorized, .provisional:
            let alertsOff = settings.alertSetting == .disabled
            let lockOff = settings.lockScreenSetting == .disabled
            let centerOff = settings.notificationCenterSetting == .disabled
            if alertsOff && lockOff && centerOff {
                return .alertsDisabled
            }
            return nil
        default:
            return nil
        }
    }

    // MARK: – Pending audit

    func pendingRequestCount() async -> Int {
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        return pending.count
    }

    // MARK: – Schedule all for person

    func scheduleAll(for person: Person) {
        let built = buildPersonalCandidates(for: person)
        let requests = built.map(\.request)
        let prefix = person.id.uuidString
        let center = UNUserNotificationCenter.current()

        // Cancel completion před add — stejný pattern jako u denního přehledu.
        center.getPendingNotificationRequests { pending in
            let stale = pending
                .map(\.identifier)
                .filter { id in
                    id.hasPrefix(prefix) && !id.contains(self.onetimeMarker)
                }
            center.removePendingNotificationRequests(withIdentifiers: stale)

            self.addRequestsRespectingLimit(
                requests,
                center: center,
                existingAfterRemoval: pending.filter { !stale.contains($0.identifier) }
            )
        }
    }

    func cancelAll(for person: Person) {
        let center = UNUserNotificationCenter.current()
        let prefix = person.id.uuidString
        center.getPendingNotificationRequests { requests in
            let ids = requests
                .map(\.identifier)
                .filter { $0.hasPrefix(prefix) }
            center.removePendingNotificationRequests(withIdentifiers: ids)
        }
    }

    // MARK: – Gift reminder

    func scheduleGiftReminder(personId: String, personName: String,
                              eventMonth: Int, eventDay: Int,
                              daysBefore: Int, eventKind: String, eventLabel: String) {
        guard let comps = giftReminderComponents(eventMonth: eventMonth, eventDay: eventDay, daysBefore: daysBefore)
        else { return }

        let content = UNMutableNotificationContent()
        content.title = "🎁 Dárek pro \(personName)"
        content.body = "\(personName) má za \(daysBefore) dní \(eventLabel). Už máš dárek?"
        content.sound = .default
        content.categoryIdentifier = "GIFT_REMINDER"
        content.userInfo = ["personId": personId, "eventKind": eventKind]

        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
        let request = UNNotificationRequest(
            identifier: "\(personId)-gift-\(eventKind)",
            content: content,
            trigger: trigger
        )
        addRequestsRespectingLimit([request], center: UNUserNotificationCenter.current(), existingAfterRemoval: nil)
    }

    /// Naplánuje jednorázovou připomínku na dárek na konkrétní datum (z "Připomenout znovu")
    func scheduleOneTimeGiftReminder(for person: Person, eventKind: String, at date: Date) {
        let content = UNMutableNotificationContent()
        content.title = "🎁 Dárek pro \(person.name)"
        content.body = "Nezapomeň koupit dárek pro \(person.name)!"
        content.sound = .default
        content.categoryIdentifier = "GIFT_REMINDER"
        content.userInfo = ["personId": person.id.uuidString, "eventKind": eventKind]

        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(
            identifier: "\(person.id)-gift-\(eventKind)-onetime-\(Int(date.timeIntervalSince1970))",
            content: content,
            trigger: trigger
        )
        addRequestsRespectingLimit([request], center: UNUserNotificationCenter.current(), existingAfterRemoval: nil)
    }

    // MARK: – Full reschedule (launch / scene active / BG)

    /// Přepočítá osobní připomínky + denní přehled. Preferuje nejbližší události při limitu 64.
    func rescheduleEverything(
        people: [Person],
        digestEnabled: Bool,
        hour: Int,
        minute: Int,
        completion: (() -> Void)? = nil
    ) {
        // Snapshot na volajícím vlákně — SwiftData objekty nečíst v completion handleru.
        var personal = people.flatMap { buildPersonalCandidates(for: $0) }
        personal.sort { $0.sortDate < $1.sortDate }

        let digestRequests: [UNNotificationRequest]
        if digestEnabled {
            // Dočasně sestav max horizont; finální počet ořízne budget níž.
            digestRequests = buildDigestRequests(hour: hour, minute: minute, people: people, dayCount: Self.preferredDigestDays)
        } else {
            digestRequests = []
        }

        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { pending in
            let preserved = pending.filter { $0.identifier.contains(self.onetimeMarker) }
            let managedIds = pending
                .map(\.identifier)
                .filter { id in
                    if id.hasPrefix(self.digestPrefix) { return true }
                    if id.contains(self.onetimeMarker) { return false }
                    return id.contains("-nameday-") || id.contains("-birthday-") || id.contains("-gift-")
                }

            center.removePendingNotificationRequests(withIdentifiers: managedIds)

            let reservedForOnetimes = preserved.count
            var budget = max(0, Self.pendingLimit - reservedForOnetimes)

            var selectedPersonal: [UNNotificationRequest] = []
            let digestBudgetFloor = digestEnabled ? Self.minimumDigestDays : 0
            let personalCap = max(0, budget - digestBudgetFloor)

            for candidate in personal {
                if selectedPersonal.count >= personalCap { break }
                selectedPersonal.append(candidate.request)
            }

            budget -= selectedPersonal.count

            var selectedDigest: [UNNotificationRequest] = []
            if digestEnabled && budget > 0 {
                let digestCount = min(digestRequests.count, budget)
                selectedDigest = Array(digestRequests.prefix(digestCount))
                if selectedPersonal.count < personal.count
                    || digestCount < Self.preferredDigestDays {
                    print("⚠️ Notification budget: personal \(selectedPersonal.count)/\(personal.count), digest \(digestCount)/\(Self.preferredDigestDays), limit \(Self.pendingLimit)")
                }
            } else if selectedPersonal.count < personal.count {
                print("⚠️ Notification budget: personal \(selectedPersonal.count)/\(personal.count) (digest off), limit \(Self.pendingLimit)")
            }

            let toAdd = selectedPersonal + selectedDigest
            let group = DispatchGroup()
            for request in toAdd {
                group.enter()
                center.add(request) { error in
                    if let error {
                        print("⚠️ Notification add failed [\(request.identifier)]: \(error.localizedDescription)")
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                completion?()
            }
        }

        scheduleNextBGRefresh()
    }

    // MARK: – Daily digest

    /// Naplánuje denní ranní přehled na delší horizont (až `preferredDigestDays`).
    /// Volej při každém spuštění aplikace, pokud je funkce zapnuta — raději přes `rescheduleEverything`.
    func scheduleDailyDigest(hour: Int, minute: Int, people: [Person]) {
        let requests = buildDigestRequests(
            hour: hour,
            minute: minute,
            people: people,
            dayCount: Self.preferredDigestDays
        )

        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { pending in
            let stale = pending
                .filter { $0.identifier.hasPrefix(self.digestPrefix) }
                .map(\.identifier)
            center.removePendingNotificationRequests(withIdentifiers: stale)

            let remainingBudget = max(0, Self.pendingLimit - (pending.count - stale.count))
            let capped = Array(requests.prefix(remainingBudget))
            if capped.count < requests.count {
                print("⚠️ Digest capped to \(capped.count)/\(requests.count) due to pending limit")
            }
            for request in capped {
                center.add(request) { error in
                    if let error {
                        print("⚠️ Notification add failed [\(request.identifier)]: \(error.localizedDescription)")
                    }
                }
            }
        }

        scheduleNextBGRefresh()
    }

    func cancelDailyDigest() {
        UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
            let ids = requests
                .filter { $0.identifier.hasPrefix(self.digestPrefix) }
                .map(\.identifier)
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        }
    }

    // MARK: – Background refresh

    func registerBGRefreshTask() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.bgRefreshTaskIdentifier,
            using: nil
        ) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self.handleBGRefresh(refreshTask)
        }
    }

    func scheduleNextBGRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.bgRefreshTaskIdentifier)
        // Systém rozhodne o přesném čase; ~12 h je rozumný hint.
        request.earliestBeginDate = Date(timeIntervalSinceNow: 12 * 60 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("⚠️ BGAppRefresh schedule failed: \(error.localizedDescription)")
        }
    }

    func handleBGRefresh(_ task: BGAppRefreshTask) {
        scheduleNextBGRefresh()

        let work = Task {
            do {
                let container = try ModelContainer(for: Person.self, Anniversary.self)
                let context = ModelContext(container)
                let people = try context.fetch(FetchDescriptor<Person>())
                let defaults = UserDefaults.standard
                let digestEnabled = defaults.bool(forKey: "dailyDigestEnabled")
                let hour = defaults.object(forKey: "dailyDigestHour") as? Int ?? 8
                let minute = defaults.object(forKey: "dailyDigestMinute") as? Int ?? 0

                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    self.rescheduleEverything(
                        people: people,
                        digestEnabled: digestEnabled,
                        hour: hour,
                        minute: minute
                    ) {
                        cont.resume()
                    }
                }
                task.setTaskCompleted(success: true)
            } catch {
                print("⚠️ BGAppRefresh failed: \(error.localizedDescription)")
                task.setTaskCompleted(success: false)
            }
        }

        task.expirationHandler = {
            work.cancel()
            task.setTaskCompleted(success: false)
        }
    }

    // MARK: – Private helpers

    private struct PersonalCandidate {
        let request: UNNotificationRequest
        let sortDate: Date
    }

    private func buildPersonalCandidates(for person: Person) -> [PersonalCandidate] {
        var result: [PersonalCandidate] = []
        let cal = Calendar.current

        if let (m, d) = person.nameDayComponents {
            let next = NameDayService.shared.nextOccurrence(month: m, day: d)
            if person.notifyOnDay {
                result.append(PersonalCandidate(
                    request: makeRepeatingRequest(
                        id: "\(person.id)-nameday-on",
                        title: "🎉 Dnes má svátek \(person.name)!",
                        body: "Nezapomeň popřát.",
                        month: m, day: d, hour: person.notifyHour, minute: person.notifyMinute
                    ),
                    sortDate: dateOnDay(next, hour: person.notifyHour, minute: person.notifyMinute)
                ))
            }
            if person.notifyDayBefore {
                let (bm, bd) = dayBefore(month: m, day: d)
                let beforeDate = cal.date(byAdding: .day, value: -1, to: next) ?? next
                result.append(PersonalCandidate(
                    request: makeRepeatingRequest(
                        id: "\(person.id)-nameday-before",
                        title: "Zítra má svátek \(person.name)",
                        body: "Připrav si přání na zítra.",
                        month: bm, day: bd, hour: 20, minute: 0
                    ),
                    sortDate: dateOnDay(beforeDate, hour: 20, minute: 0)
                ))
            }
            if person.giftReminderNameDay {
                let giftDate = cal.date(byAdding: .day, value: -person.giftDaysBeforeNameDay, to: next) ?? next
                if let comps = giftReminderComponents(
                    eventMonth: m, eventDay: d, daysBefore: person.giftDaysBeforeNameDay
                ) {
                    let content = UNMutableNotificationContent()
                    content.title = "🎁 Dárek pro \(person.name)"
                    content.body = "\(person.name) má za \(person.giftDaysBeforeNameDay) dní svátek. Už máš dárek?"
                    content.sound = .default
                    content.categoryIdentifier = "GIFT_REMINDER"
                    content.userInfo = ["personId": person.id.uuidString, "eventKind": "nameday"]
                    let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
                    result.append(PersonalCandidate(
                        request: UNNotificationRequest(
                            identifier: "\(person.id)-gift-nameday",
                            content: content,
                            trigger: trigger
                        ),
                        sortDate: dateOnDay(giftDate, hour: 10, minute: 0)
                    ))
                }
            }
        }

        if let (m, d) = person.birthdayComponents {
            let next = NameDayService.shared.nextOccurrence(month: m, day: d)
            // Věk nezatavovat do repeating body — po roce by byl špatně.
            if person.notifyOnDay {
                result.append(PersonalCandidate(
                    request: makeRepeatingRequest(
                        id: "\(person.id)-birthday-on",
                        title: "🎂 Dnes má narozeniny \(person.name)!",
                        body: "Nezapomeň popřát.",
                        month: m, day: d, hour: person.notifyHour, minute: person.notifyMinute
                    ),
                    sortDate: dateOnDay(next, hour: person.notifyHour, minute: person.notifyMinute)
                ))
            }
            if person.notifyDayBefore {
                let (bm, bd) = dayBefore(month: m, day: d)
                let beforeDate = cal.date(byAdding: .day, value: -1, to: next) ?? next
                result.append(PersonalCandidate(
                    request: makeRepeatingRequest(
                        id: "\(person.id)-birthday-before",
                        title: "Zítra má narozeniny \(person.name)",
                        body: "Připrav si přání na zítra.",
                        month: bm, day: bd, hour: 20, minute: 0
                    ),
                    sortDate: dateOnDay(beforeDate, hour: 20, minute: 0)
                ))
            }
            if person.giftReminderBirthday {
                let giftDate = cal.date(byAdding: .day, value: -person.giftDaysBeforeBirthday, to: next) ?? next
                if let comps = giftReminderComponents(
                    eventMonth: m, eventDay: d, daysBefore: person.giftDaysBeforeBirthday
                ) {
                    let content = UNMutableNotificationContent()
                    content.title = "🎁 Dárek pro \(person.name)"
                    content.body = "\(person.name) má za \(person.giftDaysBeforeBirthday) dní narozeniny. Už máš dárek?"
                    content.sound = .default
                    content.categoryIdentifier = "GIFT_REMINDER"
                    content.userInfo = ["personId": person.id.uuidString, "eventKind": "birthday"]
                    let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
                    result.append(PersonalCandidate(
                        request: UNNotificationRequest(
                            identifier: "\(person.id)-gift-birthday",
                            content: content,
                            trigger: trigger
                        ),
                        sortDate: dateOnDay(giftDate, hour: 10, minute: 0)
                    ))
                }
            }
        }

        return result
    }

    private func buildDigestRequests(
        hour: Int,
        minute: Int,
        people: [Person],
        dayCount: Int
    ) -> [UNNotificationRequest] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var requests: [UNNotificationRequest] = []

        for dayOffset in 0..<dayCount {
            guard let targetDate = cal.date(byAdding: .day, value: dayOffset, to: today) else { continue }
            let month = cal.component(.month, from: targetDate)
            let day = cal.component(.day, from: targetDate)

            let calendarNames = NameDayService.shared.names(forMonth: month, day: day)
            let myPeople = people.filter {
                ($0.nameDayComponents?.month == month && $0.nameDayComponents?.day == day) ||
                ($0.birthdayComponents?.month == month && $0.birthdayComponents?.day == day)
            }

            let content = UNMutableNotificationContent()
            content.sound = .default

            if myPeople.isEmpty {
                guard !calendarNames.isEmpty else { continue }
                let names = calendarNames.prefix(4).joined(separator: ", ")
                content.title = "Dnes slaví svátek"
                content.body = names
            } else {
                let nameDayPeople = myPeople.filter {
                    $0.nameDayComponents?.month == month && $0.nameDayComponents?.day == day
                }
                let birthdayPeople = myPeople.filter {
                    $0.birthdayComponents?.month == month && $0.birthdayComponents?.day == day
                }
                var parts: [String] = []
                if !nameDayPeople.isEmpty {
                    parts.append("🎉 Svátek: " + nameDayPeople.map(\.displayName).joined(separator: ", "))
                }
                if !birthdayPeople.isEmpty {
                    parts.append("🎂 Narozeniny: " + birthdayPeople.map(\.displayName).joined(separator: ", "))
                }
                if !calendarNames.isEmpty {
                    parts.append("📅 " + calendarNames.prefix(3).joined(separator: ", "))
                }
                content.title = "Slavíme dnes!"
                content.body = parts.joined(separator: "\n")
            }

            var dc = cal.dateComponents([.year, .month, .day], from: targetDate)
            dc.hour = hour
            dc.minute = minute
            let trigger = UNCalendarNotificationTrigger(dateMatching: dc, repeats: false)
            let year = cal.component(.year, from: targetDate)
            let id = "\(digestPrefix)\(year)-\(String(format: "%02d", month))-\(String(format: "%02d", day))"
            requests.append(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }

        return requests
    }

    private func makeRepeatingRequest(
        id: String,
        title: String,
        body: String,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int
    ) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        var dc = DateComponents()
        dc.month = month
        dc.day = day
        dc.hour = hour
        dc.minute = minute
        let trigger = UNCalendarNotificationTrigger(dateMatching: dc, repeats: true)
        return UNNotificationRequest(identifier: id, content: content, trigger: trigger)
    }

    /// Při ad-hoc add (jedna osoba / one-shot) respektuj zbývající kapacitu a loguj chyby.
    private func addRequestsRespectingLimit(
        _ requests: [UNNotificationRequest],
        center: UNUserNotificationCenter,
        existingAfterRemoval: [UNNotificationRequest]?
    ) {
        if let existing = existingAfterRemoval {
            let budget = max(0, Self.pendingLimit - existing.count)
            let capped = Array(requests.prefix(budget))
            if capped.count < requests.count {
                print("⚠️ Skipping \(requests.count - capped.count) notification(s); pending limit \(Self.pendingLimit)")
            }
            for request in capped {
                center.add(request) { error in
                    if let error {
                        print("⚠️ Notification add failed [\(request.identifier)]: \(error.localizedDescription)")
                    }
                }
            }
            return
        }

        center.getPendingNotificationRequests { pending in
            let budget = max(0, Self.pendingLimit - pending.count)
            let capped = Array(requests.prefix(budget))
            if capped.count < requests.count {
                print("⚠️ Skipping \(requests.count - capped.count) notification(s); pending limit \(Self.pendingLimit)")
            }
            for request in capped {
                center.add(request) { error in
                    if let error {
                        print("⚠️ Notification add failed [\(request.identifier)]: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private func dateOnDay(_ day: Date, hour: Int, minute: Int) -> Date {
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: day)
        comps.hour = hour
        comps.minute = minute
        return cal.date(from: comps) ?? day
    }

    private func dayBefore(month: Int, day: Int) -> (Int, Int) {
        var comps = DateComponents()
        comps.month = month
        comps.day = day
        comps.year = Calendar.current.component(.year, from: Date())
        let cal = Calendar.current
        guard let date = cal.date(from: comps),
              let prev = cal.date(byAdding: .day, value: -1, to: date) else { return (month, day) }
        return (cal.component(.month, from: prev), cal.component(.day, from: prev))
    }

    private func giftReminderComponents(eventMonth: Int, eventDay: Int, daysBefore: Int) -> DateComponents? {
        var comps = DateComponents()
        comps.month = eventMonth
        comps.day = eventDay
        comps.year = Calendar.current.component(.year, from: Date())
        let cal = Calendar.current
        guard let eventDate = cal.date(from: comps),
              let reminderDate = cal.date(byAdding: .day, value: -daysBefore, to: eventDate) else { return nil }
        var result = DateComponents()
        result.month = cal.component(.month, from: reminderDate)
        result.day = cal.component(.day, from: reminderDate)
        result.hour = 10
        result.minute = 0
        return result
    }
}

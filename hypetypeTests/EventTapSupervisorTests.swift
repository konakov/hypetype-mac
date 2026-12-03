//
//  EventTapSupervisorTests.swift
//  hypetypeTests
//
//  Жизненный цикл Event Tap: повторы при отказе системы, backoff, stop во время
//  повтора, двойной start, watchdog (re-enable / пересоздание).
//

import Foundation
import Testing
@testable import hypetype

/// Ручной планировщик: задачи копятся, тест сам решает, когда их выполнить.
final class ManualScheduler: TapScheduling {
    final class Task: TapScheduledTask {
        let delay: TimeInterval
        let block: () -> Void
        var isCancelled = false
        init(delay: TimeInterval, block: @escaping () -> Void) { self.delay = delay; self.block = block }
        func cancel() { isCancelled = true }
    }

    private(set) var tasks: [Task] = []
    var live: [Task] { tasks.filter { !$0.isCancelled } }

    func schedule(after delay: TimeInterval, _ block: @escaping () -> Void) -> TapScheduledTask {
        let t = Task(delay: delay, block: block)
        tasks.append(t)
        return t
    }

    /// Выполнить самую раннюю живую задачу; вернуть её задержку.
    @discardableResult
    func runNext() -> TimeInterval? {
        guard let t = live.first else { return nil }
        tasks.removeAll { $0 === t }
        t.block()
        return t.delay
    }
}

/// Фейковая «система»: управляем успехом создания и «здоровьем» tap.
final class FakeTap {
    var createResults: [Bool] = []      // по очереди; пусто → true
    var createCalls = 0
    var removeCalls = 0
    var exists = false
    var alive = true
    var reenableWorks = true
    var shouldRun = true

    var hooks: EventTapSupervisor.Hooks {
        .init(
            createTap: { [unowned self] in
                createCalls += 1
                let ok = createResults.isEmpty ? true : createResults.removeFirst()
                if ok { exists = true; alive = true }
                return ok
            },
            removeTap: { [unowned self] in
                if exists { removeCalls += 1 }
                exists = false
            },
            isTapAlive: { [unowned self] in exists && alive },
            reenableTap: { [unowned self] in
                guard exists, reenableWorks else { return false }
                alive = true
                return true
            },
            shouldRun: { [unowned self] in shouldRun }
        )
    }
}

@MainActor
struct EventTapSupervisorTests {

    private func make() -> (EventTapSupervisor, FakeTap, ManualScheduler) {
        let fake = FakeTap()
        let sched = ManualScheduler()
        return (EventTapSupervisor(hooks: fake.hooks, scheduler: sched), fake, sched)
    }

    // MARK: - Backoff

    @Test func retryDelaysGrowAndCap() {
        let delays = (1...7).map { EventTapSupervisor.retryDelay(afterAttempt: $0) }
        #expect(delays == [2, 4, 8, 16, 30, 30, 30])
    }

    @Test func failureLoggingIsThrottled() {
        let logged = (1...25).filter { EventTapSupervisor.shouldLogFailure(attempt: $0) }
        #expect(logged == [1, 2, 3, 10, 20])
    }

    // MARK: - Создание и повторы

    @Test func startSucceedsImmediately() {
        let (sup, fake, sched) = make()
        sup.start()
        #expect(sup.state == .running)
        #expect(fake.createCalls == 1)
        #expect(sched.live.count == 1)                                   // только watchdog
        #expect(sched.live.first?.delay == EventTapSupervisor.watchdogInterval)
    }

    @Test func failsThenSucceedsAfterRetries() {
        let (sup, fake, sched) = make()
        fake.createResults = [false, false, true]
        var recovered: [String] = []
        sup.onRecovered = { recovered.append($0) }

        sup.start()
        #expect(sup.state == .waitingForSystem(attempt: 1))
        #expect(sched.runNext() == 2)
        #expect(sup.state == .waitingForSystem(attempt: 2))
        #expect(sched.runNext() == 4)
        #expect(sup.state == .running)
        #expect(fake.createCalls == 3)
        #expect(recovered.count == 1)
    }

    @Test func stopCancelsPendingRetry() {
        let (sup, fake, sched) = make()
        fake.createResults = [false]
        sup.start()
        sup.stop()
        #expect(sup.state == .stopped)
        #expect(sched.live.isEmpty)
        #expect(fake.createCalls == 1)
    }

    @Test func retryStopsWhenUserDisablesFeature() {
        let (sup, fake, sched) = make()
        fake.createResults = [false]
        sup.start()
        fake.shouldRun = false
        sched.runNext()
        #expect(sup.state == .stopped)
        #expect(fake.createCalls == 1)
        #expect(sched.live.isEmpty)
    }

    @Test func doubleStartDoesNotLeakTap() {
        let (sup, fake, sched) = make()
        sup.start()
        sup.start()
        #expect(fake.removeCalls == 1)        // старый убран перед созданием нового
        #expect(fake.exists)
        #expect(sched.live.count == 1)        // один watchdog, не два
    }

    @Test func stopRemovesTap() {
        let (sup, fake, _) = make()
        sup.start()
        sup.stop()
        #expect(!fake.exists)
        #expect(fake.removeCalls == 1)
    }

    @Test func stateChangesAreReported() {
        let (sup, fake, sched) = make()
        fake.createResults = [false, true]
        var states: [EventTapSupervisor.State] = []
        sup.onStateChange = { states.append($0) }
        sup.start()
        sched.runNext()
        sup.stop()
        #expect(states == [.waitingForSystem(attempt: 1), .running, .stopped])
    }

    // MARK: - Watchdog

    @Test func watchdogKeepsHealthyTapAndReschedules() {
        let (sup, fake, sched) = make()
        sup.start()
        sched.runNext()
        #expect(sup.state == .running)
        #expect(fake.createCalls == 1)
        #expect(sched.live.count == 1)
    }

    @Test func watchdogReenablesDisabledTap() {
        let (sup, fake, sched) = make()
        sup.start()
        fake.alive = false
        sched.runNext()
        #expect(sup.state == .running)
        #expect(fake.alive)
        #expect(fake.createCalls == 1)         // не пересоздавали
        #expect(sched.live.count == 1)
    }

    @Test func watchdogRecreatesDeadTap() {
        let (sup, fake, sched) = make()
        sup.start()
        fake.alive = false
        fake.reenableWorks = false
        sched.runNext()
        #expect(sup.state == .running)
        #expect(fake.createCalls == 2)
        #expect(sched.live.count == 1)
    }

    @Test func watchdogFallsBackToRetriesWhenRecreateFails() {
        let (sup, fake, sched) = make()
        sup.start()
        fake.alive = false
        fake.reenableWorks = false
        fake.createResults = [false, true]
        sched.runNext()                                  // watchdog → пересоздание не вышло
        #expect(sup.state == .waitingForSystem(attempt: 1))
        #expect(sched.live.count == 1)
        sched.runNext()                                  // повтор → успех
        #expect(sup.state == .running)
    }

    @Test func healthCheckStopsWhenFeatureDisabled() {
        let (sup, fake, _) = make()
        sup.start()
        fake.shouldRun = false
        sup.checkHealth()
        #expect(sup.state == .stopped)
        #expect(!fake.exists)
    }

    @Test func healthCheckIgnoredWhenNotRunning() {
        let (sup, fake, _) = make()
        sup.checkHealth()
        #expect(sup.state == .stopped)
        #expect(fake.createCalls == 0)
    }
}

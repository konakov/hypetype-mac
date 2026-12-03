//
//  EventTapSupervisor.swift
//  hypetype
//
//  Держит Event Tap живым: повторяет создание с нарастающей паузой, если система
//  отказала, и периодически проверяет, что работающий tap не умер (отзыв доступа,
//  сон, сбой TCC). Сам CGEvent здесь не трогает — только решает, когда и что делать;
//  операции с tap приходят снаружи через Hooks, поэтому логика покрыта тестами.
//

import Foundation

/// Отложенная задача, которую можно отменить.
protocol TapScheduledTask: AnyObject {
    func cancel()
}

/// Планировщик отложенных задач (в приложении — главная очередь, в тестах — ручной).
protocol TapScheduling {
    func schedule(after delay: TimeInterval, _ block: @escaping () -> Void) -> TapScheduledTask
}

extension DispatchWorkItem: TapScheduledTask {}

struct MainQueueTapScheduler: TapScheduling {
    func schedule(after delay: TimeInterval, _ block: @escaping () -> Void) -> TapScheduledTask {
        let item = DispatchWorkItem(block: block)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }
}

final class EventTapSupervisor {

    enum State: Equatable {
        case stopped
        case running
        /// Система не дала создать tap; ждём и повторяем. attempt — номер неудачной попытки.
        case waitingForSystem(attempt: Int)
    }

    struct Hooks {
        /// Создать tap и повесить на run loop. true — успех.
        var createTap: () -> Bool
        /// Уничтожить tap (если есть).
        var removeTap: () -> Void
        /// Tap существует, его mach port валиден и он включён.
        var isTapAlive: () -> Bool
        /// Попробовать включить существующий tap обратно. true — после этого он жив.
        var reenableTap: () -> Bool
        /// Должен ли перехват вообще работать (тумблер «Виртуализация»).
        var shouldRun: () -> Bool
    }

    /// Паузы между повторами: 2, 4, 8, 16, затем 30 с.
    static func retryDelay(afterAttempt attempt: Int) -> TimeInterval {
        let exp = min(max(attempt - 1, 0), 4)
        return min(2.0 * pow(2.0, Double(exp)), 30.0)
    }

    /// Логировать не каждую неудачу, а 1-ю, 2-ю, 3-ю и затем каждую 10-ю.
    static func shouldLogFailure(attempt: Int) -> Bool {
        attempt <= 3 || attempt % 10 == 0
    }

    static let watchdogInterval: TimeInterval = 30.0

    private(set) var state: State = .stopped {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    var onStateChange: ((State) -> Void)?
    /// Вызывается на каждой неудаче создания; второй аргумент — стоит ли логировать.
    var onCreateFailed: ((_ attempt: Int, _ shouldLog: Bool) -> Void)?
    var onRecovered: ((_ how: String) -> Void)?

    private let hooks: Hooks
    private let scheduler: TapScheduling
    private var pending: TapScheduledTask?

    init(hooks: Hooks, scheduler: TapScheduling = MainQueueTapScheduler()) {
        self.hooks = hooks
        self.scheduler = scheduler
    }

    deinit {
        pending?.cancel()
    }

    /// (Пере)запуск: старый tap убирается, новый создаётся сразу; при отказе — повторы.
    func start() {
        cancelPending()
        hooks.removeTap()
        attemptCreate(attempt: 1)
    }

    func stop() {
        cancelPending()
        hooks.removeTap()
        state = .stopped
    }

    /// Внеочередная проверка (например, после выхода из сна).
    func checkHealth() {
        guard state == .running else { return }
        guard hooks.shouldRun() else { stop(); return }
        if hooks.isTapAlive() { return }

        if hooks.reenableTap() {
            onRecovered?("re-enabled")
            return
        }
        // Tap мёртв и не включается — пересоздаём (через ту же логику повторов).
        cancelPending()
        hooks.removeTap()
        attemptCreate(attempt: 1, recovering: true)
    }

    // MARK: - Private

    private func attemptCreate(attempt: Int, recovering: Bool = false) {
        guard hooks.shouldRun() else {
            state = .stopped
            return
        }
        if hooks.createTap() {
            state = .running
            if attempt > 1 || recovering { onRecovered?("recreated after \(attempt) attempt(s)") }
            scheduleWatchdog()
        } else {
            state = .waitingForSystem(attempt: attempt)
            onCreateFailed?(attempt, Self.shouldLogFailure(attempt: attempt))
            let delay = Self.retryDelay(afterAttempt: attempt)
            pending = scheduler.schedule(after: delay) { [weak self] in
                guard let self else { return }
                self.pending = nil
                self.attemptCreate(attempt: attempt + 1, recovering: recovering)
            }
        }
    }

    private func scheduleWatchdog() {
        pending = scheduler.schedule(after: Self.watchdogInterval) { [weak self] in
            guard let self else { return }
            self.pending = nil
            self.checkHealth()
            if self.state == .running, self.pending == nil { self.scheduleWatchdog() }
        }
    }

    private func cancelPending() {
        pending?.cancel()
        pending = nil
    }
}

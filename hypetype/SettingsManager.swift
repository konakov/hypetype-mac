//
//  SettingsManager.swift
//  hypetype
//
//  Управление настройками приложения
//

import Foundation
import Combine

class SettingsManager: ObservableObject {
    static let shared = SettingsManager()
    
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "isEnabled")
        }
    }

    /// Пользователь хоть раз явно выбирал вкл/выкл (иначе — первый запуск).
    var hasExplicitChoice: Bool {
        UserDefaults.standard.object(forKey: "isEnabled") != nil
    }

    private init() {
        self.isEnabled = UserDefaults.standard.object(forKey: "isEnabled") as? Bool ?? false
    }
}

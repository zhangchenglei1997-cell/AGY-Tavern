//
//  AGYTavernApp.swift
//  AGYTavern
//
//  UIKit entry point: AppDelegate + SceneDelegate root = WebViewController().
//

import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {

    /// Single source of truth for supported interface orientations.
    /// Mutated on the main thread by AgyNativeBridge (reader / fullscreen landscape).
    static var orientationMask: UIInterfaceOrientationMask = .allButUpsideDown

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // Keep the same low-glare dark chrome as the Android client while pages load.
        let background = UIColor(red: 14.0 / 255.0, green: 16.0 / 255.0, blue: 24.0 / 255.0, alpha: 1.0)
        UIWindow.appearance().backgroundColor = background
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(
            name: "Default Configuration",
            sessionRole: connectingSceneSession.role
        )
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let background = UIColor(red: 14.0 / 255.0, green: 16.0 / 255.0, blue: 24.0 / 255.0, alpha: 1.0)
        let window = UIWindow(windowScene: windowScene)
        window.backgroundColor = background
        window.rootViewController = WebViewController()
        window.makeKeyAndVisible()
        self.window = window
    }
}
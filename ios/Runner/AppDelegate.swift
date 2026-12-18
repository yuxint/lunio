import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // 冷启动时由场景桥先认领本地插件 URL，避免 Flutter 把插件链接
    // 当成页面路径交给 go_router（详见 LocalPluginHost.swift 的注释）。
    guard let registrar = engineBridge.pluginRegistry.registrar(
      forPlugin: "LunioLocalPluginSceneBridge"
    ) else {
      return
    }
    let sceneBridge = LocalPluginSceneBridge()
    registrar.addSceneDelegate(sceneBridge)
    registrar.publish(sceneBridge)
  }
}

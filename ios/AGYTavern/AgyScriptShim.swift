//
//  AgyScriptShim.swift
//  AGY-Tavern
//
//  Injected at document start (before every page script). Defines
//  `window.AgyAndroid` mirroring the Android @JavascriptInterface bridge so the
//  existing web/ frontend code runs unchanged.
//
//  Synchronous methods go through `prompt('__AGY_NATIVE__' + JSON.stringify(...))`
//  and are answered by WebViewController -> AgyNativeBridge.handleSyncPrompt.
//  Heavy / asynchronous calls (TTS speech, base64 file export, remote host
//  pairing) go through the `agy` WKWebView message handler and return an
//  immediate value.
//

import Foundation
import WebKit

enum AgyScriptShim {

    /// The user script injected into every frame, at document start.
    static func userScript() -> WKUserScript {
        WKUserScript(source: shimSource, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }

    private static let shimSource: String = """
    (function () {
      "use strict";

      // Never clobber an already-installed bridge object.
      if (typeof window === "undefined") return;
      if (window.AgyAndroid && typeof window.AgyAndroid === "object") return;

      function messageHandler() {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.agy) {
            return window.webkit.messageHandlers.agy;
          }
        } catch (e) { /* noop */ }
        return null;
      }

      // Synchronous bridge call: returns the raw string the native side answered.
      function syncCall(method, args) {
        try {
          var payload = JSON.stringify({ method: method, args: args });
          var raw = prompt("__AGY_NATIVE__" + payload);
          return raw == null ? "" : String(raw);
        } catch (e) {
          return "";
        }
      }

      // Fire-and-forget asynchronous bridge call (large payloads / side effects).
      function postAsync(method, args) {
        var h = messageHandler();
        if (h) {
          try { h.postMessage({ method: method, args: args }); } catch (e) { /* noop */ }
        }
      }

      function asBool(raw) { return raw === "true"; }

      var AgyAndroid = {};

      // ---- Orientation / fullscreen ----------------------------------------
      AgyAndroid.setFullscreenLandscape = function (enabled) {
        syncCall("setFullscreenLandscape", [!!enabled]);
      };

      AgyAndroid.setScreenOrientation = function (mode) {
        var raw = syncCall("setScreenOrientation", [String(mode || "auto")]);
        return asBool(raw);
      };

      AgyAndroid.getScreenOrientation = function () {
        return syncCall("getScreenOrientation", []);
      };

      // ---- Native TTS -------------------------------------------------------
      AgyAndroid.getNativeTtsStatus = function () {
        return syncCall("getNativeTtsStatus", []);
      };

      AgyAndroid.retryNativeTts = function () {
        var raw = syncCall("retryNativeTts", []);
        return asBool(raw);
      };

      AgyAndroid.isNativeTtsAvailable = function () {
        return asBool(syncCall("isNativeTtsAvailable", []));
      };

      AgyAndroid.getNativeTtsVoices = function () {
        return syncCall("getNativeTtsVoices", []);
      };

      AgyAndroid.speakNativeTts = function (text, voiceName, rate, utteranceId) {
        postAsync("speakNativeTts", [
          String(text || ""),
          String(voiceName || ""),
          Number(rate || 1.0),
          String(utteranceId || "")
        ]);
        return true;
      };

      AgyAndroid.stopNativeTts = function () {
        return asBool(syncCall("stopNativeTts", []));
      };

      AgyAndroid.openSystemTtsSettings = function () {
        return asBool(syncCall("openSystemTtsSettings", []));
      };

      // ---- System bar / immersive status bar -------------------------------
      AgyAndroid.setSystemBarStyle = function (bgHex, isLightBg) {
        syncCall("setSystemBarStyle", [String(bgHex || ""), !!isLightBg]);
      };

      AgyAndroid.setImmersiveStatusBar = function (hidden) {
        syncCall("setImmersiveStatusBar", [!!hidden]);
      };

      // ---- Persistent preferences ------------------------------------------
      AgyAndroid.getSharedPref = function (key) {
        return syncCall("getSharedPref", [String(key || "")]);
      };

      AgyAndroid.setSharedPref = function (key, value) {
        var raw = syncCall("setSharedPref", [String(key || ""), String(value == null ? "" : value)]);
        return asBool(raw);
      };

      // ---- Remote companion host -------------------------------------------
      AgyAndroid.getRemoteHostUrl = function () {
        return syncCall("getRemoteHostUrl", []);
      };

      AgyAndroid.setRemoteHostUrl = function (url) {
        // Validate synchronously (invalid addresses return false); reachability
        // probing/loading still happens asynchronously on the native side.
        var raw = syncCall("setRemoteHostUrl", [String(url || "")]);
        return asBool(raw);
      };

      AgyAndroid.switchToLocalMode = function () {
        var raw = syncCall("switchToLocalMode", []);
        return asBool(raw);
      };

      // ---- File export ------------------------------------------------------
      AgyAndroid.saveBase64File = function (filename, mimeType, base64Data) {
        postAsync("saveBase64File", [
          String(filename || ""),
          String(mimeType || ""),
          String(base64Data || "")
        ]);
        return true;
      };

      try {
        Object.defineProperty(window, "AgyIOS", {
          value: true,
          writable: false,
          configurable: false,
          enumerable: false
        });
      } catch (e) {
        window.AgyIOS = true;
      }

      try {
        Object.defineProperty(window, "AgyAndroid", {
          value: AgyAndroid,
          writable: true,
          configurable: true,
          enumerable: false
        });
      } catch (e) {
        window.AgyAndroid = AgyAndroid;
      }
    })();
    """
}

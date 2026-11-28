package com.junhee.stockadvisor

import android.content.Context
import android.webkit.CookieManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    // 강제 종료(프로세스 사망) 뒤에도 로그인이 유지되게 하는 채널입니다.
    //
    // WebView 쿠키는 디스크에 늦게 저장되거나 저장되지 않은 채로 프로세스가
    // 죽는 경우가 있어서, 강제 종료 후 다시 열면 로그인이 풀려 있었어요
    // (flush만으로는 해결되지 않았습니다). 그래서 앱이 직접 앱 전용 저장소에
    // 쿠키를 백업해 뒀다가, 앱을 열 때 WebView에 비어 있으면 되돌려 넣습니다.
    //
    //  - flush:   WebView 쿠키를 디스크에 바로 저장
    //  - backup:  지금 쿠키를 암호화해 앱 전용 저장소에 백업(로그인 상태 유지 세션만)
    //  - restore: WebView에 로그인 쿠키가 없을 때만 백업을 되돌림
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "flush" -> {
                        CookieManager.getInstance().flush()
                        result.success(null)
                    }
                    "backup" -> {
                        backupCookies()
                        result.success(null)
                    }
                    "restore" -> {
                        result.success(restoreCookies())
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun prefs() = getSharedPreferences("cookie_backup", Context.MODE_PRIVATE)

    private fun backupCookies() {
        val cookies = CookieManager.getInstance().getCookie(SITE_URL) ?: ""
        val hasSession = cookies.contains(SESSION_TOKEN)
        // "로그인 상태 유지"를 끈 로그인(sa_session_only 표시)은 앱을 닫으면
        // 로그아웃되는 게 맞아서 백업하지 않아요. 로그아웃해서 세션 쿠키가
        // 없어진 경우에도 백업을 지웁니다.
        if (!hasSession || cookies.contains(SESSION_ONLY)) {
            clearBackup()
            return
        }
        saveBackup(cookies, System.currentTimeMillis())
    }

    // 암호화해서 저장합니다. 암호화에 실패하면 평문으로 남기지 않고 백업을 지웁니다.
    private fun saveBackup(cookies: String, savedAt: Long) {
        val encrypted = CookieCrypto.encrypt(cookies)
        if (encrypted == null) {
            clearBackup()
            return
        }
        prefs().edit()
            .putString(KEY_ENCRYPTED_COOKIES, encrypted)
            .putLong(KEY_SAVED_AT, savedAt)
            .remove(KEY_LEGACY_COOKIES)
            .commit()
    }

    // 백업을 읽습니다. 이전 버전이 남긴 평문 백업은 이때 암호화 형식으로 옮겨서,
    // 업데이트한 사용자의 로그인이 풀리지 않게 합니다.
    private fun readBackup(savedAt: Long): String? {
        val legacy = prefs().getString(KEY_LEGACY_COOKIES, null)
        if (legacy != null) {
            saveBackup(legacy, savedAt)
            return legacy
        }
        val encrypted = prefs().getString(KEY_ENCRYPTED_COOKIES, null) ?: return null
        val cookies = CookieCrypto.decrypt(encrypted)
        if (cookies == null) clearBackup()
        return cookies
    }

    private fun clearBackup() {
        prefs().edit()
            .remove(KEY_ENCRYPTED_COOKIES)
            .remove(KEY_LEGACY_COOKIES)
            .commit()
    }

    // 앱을 새로 열 때(강제 종료 후든 일반 종료 후든) "로그인 상태 유지"를 끄고
    // 로그인한 상태면 로그인 쿠키를 지워서 로그인 화면으로 가게 합니다.
    // 안드로이드 WebView는 만료일 없는 쿠키도 디스크에 남기고 프로세스도 안
    // 죽는 경우가 많아서, 가만두면 계속 로그인된 채로 열려요.
    private fun endSessionOnlyLogin(): Boolean {
        val manager = CookieManager.getInstance()
        val current = manager.getCookie(SITE_URL) ?: ""
        if (!current.contains(SESSION_ONLY) || !current.contains(SESSION_TOKEN)) return false
        for (pair in current.split(";")) {
            val name = pair.trim().substringBefore("=")
            // 로그인 쿠키 전부 + 표시 + "만료됨" 안내용 sa_returning도 지웁니다
            // (직접 끈 로그아웃이라 만료 안내가 뜨면 이상해서요).
            if (name.contains("better-auth") || name == SESSION_ONLY || name == RETURNING) {
                manager.setCookie(SITE_URL, "$name=; Path=/; Max-Age=0; Secure; SameSite=Lax")
            }
        }
        clearBackup()
        manager.flush()
        return true
    }

    private fun restoreCookies(): Boolean {
        if (endSessionOnlyLogin()) return false
        val manager = CookieManager.getInstance()
        val current = manager.getCookie(SITE_URL) ?: ""
        if (current.contains(SESSION_TOKEN)) return false // 이미 로그인 쿠키가 있음

        val savedAt = prefs().getLong(KEY_SAVED_AT, 0L)
        // 서버 세션 만료(30일)와 같은 기간만 되살립니다.
        val remainSec = SESSION_MAX_AGE_SEC - (System.currentTimeMillis() - savedAt) / 1000
        if (remainSec <= 0) {
            clearBackup()
            return false
        }
        val saved = readBackup(savedAt) ?: return false

        for (pair in saved.split(";")) {
            val item = pair.trim()
            if (item.isEmpty() || !item.contains("=")) continue
            val name = item.substringBefore("=")
            // 로그인 쿠키는 원래처럼 JS에서 못 읽는 HttpOnly로 되돌립니다.
            val httpOnly = if (name.contains("better-auth")) "; HttpOnly" else ""
            manager.setCookie(
                SITE_URL,
                "$item; Path=/; Max-Age=$remainSec; Secure; SameSite=Lax$httpOnly",
            )
        }
        manager.flush()
        return true
    }

    companion object {
        private const val CHANNEL = "stock_advisor/cookies"
        private const val SITE_URL = "https://stock-advisor2.vercel.app"
        private const val SESSION_TOKEN = "session_token"
        private const val SESSION_ONLY = "sa_session_only"
        private const val RETURNING = "sa_returning"
        // "cookies"는 암호화하기 전 버전이 쓰던 평문 키입니다(옮긴 뒤 삭제).
        private const val KEY_LEGACY_COOKIES = "cookies"
        private const val KEY_ENCRYPTED_COOKIES = "cookies_encrypted"
        private const val KEY_SAVED_AT = "saved_at"
        private const val SESSION_MAX_AGE_SEC = 60L * 60 * 24 * 30
    }
}

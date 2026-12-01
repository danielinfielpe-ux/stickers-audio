#include <jni.h>
#include <dlfcn.h>
#include <mutex>
#include <string>

namespace {

using FnInit = char* (*)(const char* dbPath);
using FnGetStatus = char* (*)();
using FnPairPhone = char* (*)(const char* phone);
using FnSendSoundSticker = char* (*)(
    const char* webpPath,
    const char* oggPath,
    int seconds,
    int side,
    const char* waveformJson,
    const char* targetPhone
);
using FnSendPlainSticker = char* (*)(
    const char* webpPath,
    int side,
    int isAnimated,
    const char* targetPhone
);
using FnLogout = char* (*)();
using FnFreeString = void (*)(char* ptr);

struct WaSymbols {
    void* handle = nullptr;
    FnInit init = nullptr;
    FnGetStatus getStatus = nullptr;
    FnPairPhone pairPhone = nullptr;
    FnSendSoundSticker sendSoundSticker = nullptr;
    FnSendPlainSticker sendPlainSticker = nullptr;
    FnLogout logout = nullptr;
    FnFreeString freeString = nullptr;
    bool loaded = false;
    std::string loadError;
};

WaSymbols gWa;
std::mutex gWaMutex;

bool ensureWaLoaded() {
    std::lock_guard<std::mutex> lock(gWaMutex);
    if (gWa.loaded) return true;

    gWa.handle = dlopen("libwa_native.so", RTLD_NOW | RTLD_GLOBAL);
    if (!gWa.handle) {
        const char* err = dlerror();
        gWa.loadError = err ? err : "dlopen(libwa_native.so) failed";
        return false;
    }

    gWa.init = reinterpret_cast<FnInit>(dlsym(gWa.handle, "WaInit"));
    gWa.getStatus = reinterpret_cast<FnGetStatus>(dlsym(gWa.handle, "WaGetStatus"));
    gWa.pairPhone = reinterpret_cast<FnPairPhone>(dlsym(gWa.handle, "WaPairPhone"));
    gWa.sendSoundSticker = reinterpret_cast<FnSendSoundSticker>(dlsym(gWa.handle, "WaSendSoundSticker"));
    gWa.sendPlainSticker = reinterpret_cast<FnSendPlainSticker>(dlsym(gWa.handle, "WaSendPlainSticker"));
    gWa.logout = reinterpret_cast<FnLogout>(dlsym(gWa.handle, "WaLogout"));
    gWa.freeString = reinterpret_cast<FnFreeString>(dlsym(gWa.handle, "WaFreeString"));

    if (!gWa.init || !gWa.getStatus || !gWa.pairPhone || !gWa.sendSoundSticker ||
        !gWa.sendPlainSticker || !gWa.logout || !gWa.freeString) {
        gWa.loadError = "Missing exported symbol in libwa_native.so";
        return false;
    }

    gWa.loaded = true;
    return true;
}

jstring consumeGoString(JNIEnv* env, char* raw) {
    if (!raw) {
        return env->NewStringUTF("{\"ok\":false,\"error\":\"null native response\"}");
    }
    jstring res = env->NewStringUTF(raw);
    if (gWa.freeString) {
        gWa.freeString(raw);
    }
    return res;
}

jstring loadErrorJson(JNIEnv* env) {
    std::string msg = "{\"ok\":false,\"error\":\"" + gWa.loadError + "\"}";
    return env->NewStringUTF(msg.c_str());
}

std::string toStdString(JNIEnv* env, jstring s) {
    if (!s) return "";
    const char* c = env->GetStringUTFChars(s, nullptr);
    if (!c) return "";
    std::string out(c);
    env->ReleaseStringUTFChars(s, c);
    return out;
}

} // namespace

extern "C" {

JNIEXPORT jstring JNICALL
Java_de_loicezt_stickers_whatsapp_WaNativeClient_nativeInit(
    JNIEnv* env,
    jobject /* thiz */,
    jstring dbPath
) {
    if (!ensureWaLoaded()) return loadErrorJson(env);
    std::string path = toStdString(env, dbPath);
    return consumeGoString(env, gWa.init(path.c_str()));
}

JNIEXPORT jstring JNICALL
Java_de_loicezt_stickers_whatsapp_WaNativeClient_nativeGetStatus(
    JNIEnv* env,
    jobject /* thiz */
) {
    if (!ensureWaLoaded()) return loadErrorJson(env);
    return consumeGoString(env, gWa.getStatus());
}

JNIEXPORT jstring JNICALL
Java_de_loicezt_stickers_whatsapp_WaNativeClient_nativePairPhone(
    JNIEnv* env,
    jobject /* thiz */,
    jstring phone
) {
    if (!ensureWaLoaded()) return loadErrorJson(env);
    std::string phoneStr = toStdString(env, phone);
    return consumeGoString(env, gWa.pairPhone(phoneStr.c_str()));
}

JNIEXPORT jstring JNICALL
Java_de_loicezt_stickers_whatsapp_WaNativeClient_nativeSendSoundSticker(
    JNIEnv* env,
    jobject /* thiz */,
    jstring webpPath,
    jstring oggPath,
    jint seconds,
    jint side,
    jstring waveformJson,
    jstring targetPhone
) {
    if (!ensureWaLoaded()) return loadErrorJson(env);
    std::string webp = toStdString(env, webpPath);
    std::string ogg = toStdString(env, oggPath);
    std::string wf = toStdString(env, waveformJson);
    std::string target = toStdString(env, targetPhone);
    return consumeGoString(
        env,
        gWa.sendSoundSticker(
            webp.c_str(),
            ogg.c_str(),
            static_cast<int>(seconds),
            static_cast<int>(side),
            wf.c_str(),
            target.c_str()
        )
    );
}

JNIEXPORT jstring JNICALL
Java_de_loicezt_stickers_whatsapp_WaNativeClient_nativeSendPlainSticker(
    JNIEnv* env,
    jobject /* thiz */,
    jstring webpPath,
    jint side,
    jint isAnimated,
    jstring targetPhone
) {
    if (!ensureWaLoaded()) return loadErrorJson(env);
    std::string webp = toStdString(env, webpPath);
    std::string target = toStdString(env, targetPhone);
    return consumeGoString(
        env,
        gWa.sendPlainSticker(
            webp.c_str(),
            static_cast<int>(side),
            static_cast<int>(isAnimated),
            target.c_str()
        )
    );
}

JNIEXPORT jstring JNICALL
Java_de_loicezt_stickers_whatsapp_WaNativeClient_nativeLogout(
    JNIEnv* env,
    jobject /* thiz */
) {
    if (!ensureWaLoaded()) return loadErrorJson(env);
    return consumeGoString(env, gWa.logout());
}

} // extern "C"

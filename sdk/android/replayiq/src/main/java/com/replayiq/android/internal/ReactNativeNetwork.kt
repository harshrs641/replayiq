package com.replayiq.android.internal

import com.replayiq.android.ReplayIQ
import java.lang.reflect.Proxy

/**
 * React Native's networking (fetch / XMLHttpRequest) runs on the OkHttp client built by
 * `OkHttpClientProvider`. When the app hasn't set its own client factory (or only the ReplayIQ
 * React Native module's), install one that records requests with timing ([ReplayIQ.okHttp]).
 * Reflection only: the SDK doesn't depend on React Native.
 */
internal object ReactNativeNetwork {
    private const val PROVIDER = "com.facebook.react.modules.network.OkHttpClientProvider"
    private const val FACTORY = "com.facebook.react.modules.network.OkHttpClientFactory"
    private const val NAME = "ReplayIQOkHttpClientFactory"

    fun hook(): Boolean = try {
        val provider = Class.forName(PROVIDER)
        val factoryType = Class.forName(FACTORY)
        Class.forName("okhttp3.OkHttpClient")
        val current = provider.declaredFields.firstOrNull { it.name == "factory" || it.name == "sFactory" }
            ?.apply { isAccessible = true }?.get(null)
        if (current != null && Proxy.isProxyClass(current.javaClass) && current.toString() == NAME) {
            true // already installed
        } else if (current != null && !current.javaClass.name.startsWith("com.replayiq.")) {
            Log.d("React Native has an app-defined OkHttp factory: add ReplayIQ.okHttp(builder) to it for network timing")
            false
        } else {
            val createBuilder = provider.getMethod("createClientBuilder")
            val factory = Proxy.newProxyInstance(factoryType.classLoader, arrayOf(factoryType)) { proxy, m, args ->
                when (m.name) {
                    "createNewNetworkModuleClient" -> ReplayIQ.okHttp(createBuilder.invoke(null) as okhttp3.OkHttpClient.Builder).build()
                    "hashCode" -> System.identityHashCode(proxy)
                    "equals" -> proxy === args?.getOrNull(0)
                    "toString" -> NAME
                    else -> null
                }
            }
            provider.getMethod("setOkHttpClientFactory", factoryType).invoke(null, factory)
            Log.d("React Native networking recorded (OkHttpClientProvider factory)")
            true
        }
    } catch (_: ClassNotFoundException) {
        false
    } catch (_: NoClassDefFoundError) {
        false
    } catch (t: Throwable) {
        Log.d("React Native networking hook failed: $t")
        false
    }
}

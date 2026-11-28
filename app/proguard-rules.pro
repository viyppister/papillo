# Pas de reflexion utilisee : R8 peut tout optimiser agressivement.
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**
-assumenosideeffects class android.util.Log {
    public static *** d(...);
    public static *** v(...);
}

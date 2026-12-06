# Sistema i file Android generati da "flutter create": permessi Bluetooth/rete, nome app, impronta (FragmentActivity)
import re, pathlib
m = pathlib.Path('android/app/src/main/AndroidManifest.xml')
s = m.read_text()
perm = '''
    <uses-permission android:name="android.permission.INTERNET"/>
    <uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30"/>
    <uses-permission android:name="android.permission.BLUETOOTH_ADMIN" android:maxSdkVersion="30"/>
    <uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30"/>
    <uses-permission android:name="android.permission.BLUETOOTH_SCAN" android:usesPermissionFlags="neverForLocation" tools:targetApi="s"/>
    <uses-permission android:name="android.permission.BLUETOOTH_CONNECT"/>
    <uses-permission android:name="android.permission.USE_BIOMETRIC"/>
    <uses-feature android:name="android.hardware.bluetooth_le" android:required="false"/>
'''
if 'xmlns:tools' not in s:
    s = s.replace('<manifest xmlns:android="http://schemas.android.com/apk/res/android"',
                  '<manifest xmlns:android="http://schemas.android.com/apk/res/android" xmlns:tools="http://schemas.android.com/tools"', 1)
s = s.replace('<application', perm + '    <application', 1)
s = re.sub(r'android:label="[^"]*"', 'android:label="FBL Cancello"', s, count=1)
m.write_text(s)
# MainActivity -> FlutterFragmentActivity (serve a local_auth per l'impronta)
for f in pathlib.Path('android/app/src/main').rglob('MainActivity.kt'):
    t = f.read_text()
    t = t.replace('import io.flutter.embedding.android.FlutterActivity', 'import io.flutter.embedding.android.FlutterFragmentActivity')
    t = t.replace(': FlutterActivity()', ': FlutterFragmentActivity()')
    f.write_text(t)
    print('patch', f)
# minSdk almeno 23 (impronta e archivio sicuro)
for g in [pathlib.Path('android/app/build.gradle.kts'), pathlib.Path('android/app/build.gradle')]:
    if g.exists():
        t = g.read_text()
        t = re.sub(r'minSdk\s*=\s*flutter\.minSdkVersion', 'minSdk = 23', t)
        t = re.sub(r'minSdkVersion\s+flutter\.minSdkVersion', 'minSdkVersion 23', t)
        g.write_text(t)
        print('patch', g)
print(s)

# i plugin vecchi (es. flutter_blue_plus 1.34) compilano contro android-33: li porto tutti a 35.
# Il blocco va messo PRIMA di evaluationDependsOn, quindi in cima al file. Riflessione: niente classi AGP nel classpath.
root = pathlib.Path('android/build.gradle.kts')
if root.exists():
    t = root.read_text()
    blocco = '''subprojects {
    afterEvaluate {
        val ext = extensions.findByName("android")
        if (ext != null && project.name != "app") {
            try {
                ext.javaClass.getMethod("setCompileSdk", Integer::class.javaObjectType).invoke(ext, 35)
            } catch (e: Exception) {
                println("compileSdk non cambiato per " + project.name + ": " + e)
            }
        }
    }
}

'''
    if 'setCompileSdk' not in t:
        root.write_text(blocco + t)
        print('patch', root)
else:
    g = pathlib.Path('android/build.gradle')
    t = g.read_text()
    if 'compileSdkVersion 35' not in t:
        g.write_text('''subprojects {
    afterEvaluate { p -> if (p.hasProperty("android") && p.name != "app") { p.android.compileSdkVersion 35 } }
}

''' + t)
        print('patch', g)

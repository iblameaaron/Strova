import re, sys
p = sys.argv[1] + '/android/app/src/main/AndroidManifest.xml'
s = open(p).read()
perms = ['ACCESS_FINE_LOCATION', 'ACCESS_COARSE_LOCATION', 'FOREGROUND_SERVICE',
         'FOREGROUND_SERVICE_LOCATION', 'POST_NOTIFICATIONS', 'WAKE_LOCK', 'INTERNET']
add = ''.join('    <uses-permission android:name="android.permission.%s"/>\n' % x for x in perms)
s = s.replace('<application', add + '    <application', 1)
s = re.sub(r'android:label="[^"]*"', 'android:label="Train"', s, count=1)
open(p, 'w').write(s)
print('manifest patched')

# Train: lift templates + GPS activity recorder (Android)

One app with three tabs: Lift (templates, live workouts, history, PR flags), Record (GPS run/ride/walk that keeps recording with the screen locked), Activity (feed, weekly totals, records, route drawings).

Your data is stored on the phone. Cloud sync is not in this first version.

## Build the APK in the cloud (no Android Studio, no Flutter install)
1. Create a new GitHub repository (public or private).
2. Upload everything from this folder, keeping the folders: `app/`, `tools/`, and `.github/workflows/build.yml`.
   Tip: Finder hides folders that start with a dot. In GitHub use Add file > Create new file, type `.github/workflows/build.yml` as the name, and paste the contents of `build-workflow.yml`.
3. Open the Actions tab. The "Build Android APK" workflow runs on every push (or press Run workflow). It takes about 5 to 10 minutes.
4. Open the finished run, download the `train-apk` artifact at the bottom, unzip it, and you get `app-release.apk`.
5. Send the APK to your phone, tap it, and allow "install unknown apps" for the app you opened it with.
6. On first Start in Record, allow location. Choose "While using the app" or "Allow all the time", and allow notifications.

## Notes
- If the build fails, open the failed step in Actions and send me the red error text.
- Some phones kill background apps aggressively (Xiaomi, Oppo, Vivo, Samsung). Set the app's battery usage to Unrestricted and lock it in the recent-apps list so recording survives a locked screen.
- Routes are drawn as lines, not on a street map. Map tiles can be added later.

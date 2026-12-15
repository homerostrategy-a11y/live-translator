# Live Translator

Live Translator translates spoken English and Mandarin on Windows and Android. It listens for either language, shows the conversation as text, and can read the translation aloud.

## Run locally

Use the Flutter SDK with Dart 3.12.2 or later in the 3.x series. From the project root, run

```sh
cd app
flutter pub get
flutter analyze
flutter test
flutter run
```

The native audio plugin lives in `app/packages/local_audio_stream`. Windows builds need the Visual Studio C++ desktop tools and CMake. Android builds use the Android SDK and the NDK version pinned in the app build file.

## Configuration and privacy

The demo and offline tests work without a provider key. For live translation, configure the selected service in the app. Live translation can send speech or text to that provider. Obtain permission from other speakers before you use it.

`keys.example.json` and `glossary.example.json` show the configuration format. Keep personal keys, glossaries, voice samples, recordings, and conversation journals outside Git.

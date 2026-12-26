# Voltify — Smart Energy Management System

An IoT-based smart energy management system built as my final-year project
for BS Computer Software Engineering at NUML.

Voltify pairs an ESP32 energy monitor with a Flutter mobile app, so energy
use can be tracked in real time from a phone instead of read off a meter.

## What it does
- ESP32 hardware senses energy consumption (`ESP32_Energy_Monitor_Fixed.ino`)
- Readings stream to Firebase and appear on real-time dashboards in the app
- Firebase Authentication for user accounts
- Built with Bloc state management for a clean, testable app structure

## Tech stack
- **Mobile:** Flutter, Dart, Bloc
- **Backend:** Firebase (Firestore, Realtime Database, Authentication)
- **Hardware:** ESP32

## Running the app
```bash
flutter pub get
flutter run
```
You will need your own Firebase project and `google-services.json` /
`GoogleService-Info.plist` to run it against live data.

## Author
Hammad Mir — Flutter Developer, Rawalpindi, Pakistan
LinkedIn: https://www.linkedin.com/in/hammad-mir-6998b4394/

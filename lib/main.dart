import 'package:flutter/material.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:news_app/services/auth_wrapper.dart';
import 'package:news_app/services/notification_service.dart' show NotificationService, firebaseMessagingBackgroundHandler;
import 'package:news_app/services/connectivity_service.dart';
import 'package:news_app/theme/energy_theme.dart';
import 'package:news_app/theme/theme_manager.dart';
import 'package:news_app/views/Home.dart';
import 'package:news_app/views/alerts_notifications_screen.dart';
import 'package:news_app/views/login.dart';
import 'package:news_app/views/no_internet_screen.dart';
import 'package:news_app/views/onboarding_screen.dart';
import 'package:news_app/views/profile_screen.dart';
import 'package:news_app/views/register.dart';
import 'package:news_app/views/sensor_data.dart';
import 'package:news_app/views/settings_screen.dart';
import 'package:news_app/views/splash_screen.dart';
import 'package:news_app/views/terms_and_conditions.dart';
import 'firebase_options.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp();
  
  // Initialize notification service
  await NotificationService.initialize();
  
  // Initialize connectivity service
  await ConnectivityService().initialize();
  
  // Setup background message handler
  FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
  
  // Load saved theme preference
  await themeManager.loadTheme();

  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> with WidgetsBindingObserver {
  final ConnectivityService _connectivityService = ConnectivityService();
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  bool _hasInternet = true;
  bool _noInternetScreenShown = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _hasInternet = _connectivityService.hasInternet;
    
    // Listen to connectivity changes
    _connectivityService.connectivityStream.listen((hasInternet) {
      if (mounted) {
        print("Connectivity stream event: ${hasInternet ? 'CONNECTED' : 'DISCONNECTED'}");
        _handleConnectivityChange(hasInternet);
      }
    });
    
    // Also periodically check connectivity to catch any missed events
    _periodicConnectivityCheck();
  }
  
  void _periodicConnectivityCheck() {
    // Check connectivity every 5 seconds to catch any missed events
    Future.delayed(const Duration(seconds: 5), () {
      if (mounted) {
        _connectivityService.checkConnectivity().then((hasInternet) {
          if (mounted && _hasInternet != hasInternet) {
            _handleConnectivityChange(hasInternet);
          }
        });
        _periodicConnectivityCheck(); // Schedule next check
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _handleConnectivityChange(bool hasInternet) {
    print("Handling connectivity change: ${hasInternet ? 'CONNECTED' : 'DISCONNECTED'}, Screen shown: $_noInternetScreenShown");
    
    setState(() {
      _hasInternet = hasInternet;
    });

    final navigator = _navigatorKey.currentState;
    if (navigator == null) {
      print("Navigator is null, cannot handle connectivity change");
      return;
    }

    if (!hasInternet && !_noInternetScreenShown) {
      // Show no-internet screen as a modal route that blocks all navigation
      print("Showing no-internet screen");
      _noInternetScreenShown = true;
      navigator.pushAndRemoveUntil(
        MaterialPageRoute(
          builder: (context) => const NoInternetScreen(),
          fullscreenDialog: true,
          settings: const RouteSettings(name: '/no-internet'),
        ),
        (route) => false,  // Remove all previous routes - user can't go back
      );
    } else if (hasInternet && _noInternetScreenShown) {
      // Remove no-internet screen when connectivity is restored
      print("Removing no-internet screen - internet restored");
      _noInternetScreenShown = false;
      // Navigate to splash screen to restart app flow
      navigator.pushAndRemoveUntil(
        MaterialPageRoute(builder: (context) => const SplashScreen()),
        (route) => false,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    // Use ListenableBuilder to rebuild when theme changes
    return ListenableBuilder(
      listenable: themeManager,
      builder: (context, child) {
        return MaterialApp(
          navigatorKey: _navigatorKey,
          debugShowCheckedModeBanner: false,
          themeMode: themeManager.themeMode,
          theme: EnergyTheme.lightTheme,
          darkTheme: EnergyTheme.darkTheme,
          // Show no-internet screen if no internet on startup, otherwise show normal app
          home: _hasInternet ? const SplashScreen() : const NoInternetScreen(),
          routes: {
            AlertsNotificationsScreen.routeName: (_) => const AlertsNotificationsScreen(),
            SettingsScreen.routeName: (_) => const SettingsScreen(),
            ProfileScreen.routeName: (_) => const ProfileScreen(),
          },
        );
      },
    );
  }
}
import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';

class ConnectivityService {
  static final ConnectivityService _instance = ConnectivityService._internal();
  factory ConnectivityService() => _instance;
  ConnectivityService._internal();

  final Connectivity _connectivity = Connectivity();
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  bool _hasInternet = true;
  final _connectivityController = StreamController<bool>.broadcast();

  Stream<bool> get connectivityStream => _connectivityController.stream;
  bool get hasInternet => _hasInternet;

  Future<void> initialize() async {
    // Check initial connectivity
    await checkConnectivity();
    
    // Listen to connectivity changes
    _connectivitySubscription = _connectivity.onConnectivityChanged.listen(
      (List<ConnectivityResult> results) {
        _updateConnectivity(results);
      },
    );
  }

  Future<bool> checkConnectivity() async {
    try {
      final results = await _connectivity.checkConnectivity();
      return _updateConnectivity(results);
    } catch (e) {
      print("Error checking connectivity: $e");
      return false;
    }
  }

  bool _updateConnectivity(List<ConnectivityResult> results) {
    // Check if device has any network connection
    final hasConnection = results.contains(ConnectivityResult.mobile) ||
                         results.contains(ConnectivityResult.wifi) ||
                         results.contains(ConnectivityResult.ethernet);
    
    // Note: connectivity_plus only checks if device is connected to a network,
    // not if it has actual internet access. But for our use case, this is sufficient
    // as Firebase will handle actual internet connectivity checks.
    
    if (_hasInternet != hasConnection) {
      _hasInternet = hasConnection;
      print("Connectivity changed: ${hasConnection ? 'CONNECTED' : 'DISCONNECTED'}");
      _connectivityController.add(_hasInternet);
    }
    
    return _hasInternet;
  }

  void dispose() {
    _connectivitySubscription?.cancel();
    _connectivityController.close();
  }
}


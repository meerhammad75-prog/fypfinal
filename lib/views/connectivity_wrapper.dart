import 'package:flutter/material.dart';
import 'package:news_app/services/connectivity_service.dart';
import 'package:news_app/views/no_internet_screen.dart';

class ConnectivityWrapper extends StatefulWidget {
  final Widget child;
  
  const ConnectivityWrapper({super.key, required this.child});

  @override
  State<ConnectivityWrapper> createState() => _ConnectivityWrapperState();
}

class _ConnectivityWrapperState extends State<ConnectivityWrapper> {
  final ConnectivityService _connectivityService = ConnectivityService();
  bool _hasInternet = true;

  @override
  void initState() {
    super.initState();
    _hasInternet = _connectivityService.hasInternet;
    
    // Listen to connectivity changes
    _connectivityService.connectivityStream.listen((hasInternet) {
      if (mounted) {
        setState(() {
          _hasInternet = hasInternet;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    // If no internet, show no-internet screen, otherwise show child
    if (!_hasInternet) {
      return const NoInternetScreen();
    }
    
    return widget.child;
  }
}


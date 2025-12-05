import 'dart:async';
import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_database/firebase_database.dart'; // Realtime Database
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

// ADDED AUTH SERVICES IMPORT
import 'package:news_app/services/auth.dart';
import 'package:news_app/theme/theme_manager.dart';
import 'package:news_app/theme/energy_theme.dart';

import 'support_screens.dart';
import 'about_screen.dart';
import 'notifications_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({Key? key}) : super(key: key);
  static const routeName = '/settings';

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  // State Variables
  bool _isDarkMode = false;
  String _selectedTimezone = "PKT (UTC+5)";
  bool _isLoading = false;

  // Timezone List
  final List<String> _timezones = [
    "PKT (UTC+5)",
    "IST (UTC+5:30)",
    "EST (UTC-5)",
    "PST (UTC-8)",
    "GMT (UTC+0)",
    "System Default"
  ];

  @override
  void initState() {
    super.initState();
    _loadLocalSettings();
  }

  // Load Settings from Local Storage
  Future<void> _loadLocalSettings() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _isDarkMode = themeManager.themeMode == ThemeMode.dark;
      _selectedTimezone = prefs.getString('timezone') ?? "PKT (UTC+5)";
    });
  }

  // Save WiFi to Firebase Realtime Database (new path)
  Future<void> _saveWifiCredentials(String ssid, String password) async {
    Navigator.pop(context); // Close Bottom Sheet
    setState(() => _isLoading = true);

    try {
      DatabaseReference ref = FirebaseDatabase.instance.ref('energyMonitor/config');

      await ref.set({
        'wifiSSID': ssid,
        'wifiPassword': password,
        'updatedAt': ServerValue.timestamp,
      });

      _showSuccessSnackbar("WiFi Credentials sent to ESP32!");
      
      // Show waiting dialog
      if (mounted) {
        showDialog(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(),
                const SizedBox(height: 16),
                const Text("Waiting for ESP32 to connect..."),
                const SizedBox(height: 8),
                Text(
                  "This may take up to 30 seconds",
                  style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
                ),
              ],
            ),
          ),
        );
      }
      
      // Wait for ESP32 to reboot and connect (check multiple times)
      // ESP32 needs time to: reboot (5-10s) + connect to WiFi (5-15s) + establish Firebase (5-10s)
      // Total: 15-35 seconds, so we check for up to 60 seconds
      bool connectedToCorrectWiFi = false;
      String? actualConnectedSSID;
      bool esp32Online = false;
      
      // Store the timestamp when we sent the credentials (in seconds, as Firebase timestamp is in seconds)
      final sentTimestampSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      
      // Wait initial 15 seconds for ESP32 to reboot and start connecting
      await Future.delayed(const Duration(seconds: 15));
      
      // Now check multiple times to see if ESP32 connected
      for (int i = 0; i < 9; i++) {  // Check 9 more times (45 seconds) after initial wait
        await Future.delayed(const Duration(seconds: 5));
        
        // Check connection and verify SSID
        final result = await _checkESP32ConnectionWithSSID(ssid, showDialog: false);
        esp32Online = result['online'] as bool? ?? false;
        actualConnectedSSID = result['ssid'] as String?;
        
        // Only proceed if ESP32 is online
        if (!esp32Online) {
          continue; // ESP32 not online yet, keep waiting
        }
        
        // ESP32 is online - verify it actually processed our new credentials
        // Check if config was updated AFTER we sent the credentials
        final configRef = FirebaseDatabase.instance.ref('energyMonitor/config/updatedAt');
        try {
          final configSnapshot = await configRef.once().timeout(const Duration(seconds: 3));
          if (configSnapshot.snapshot.exists) {
            final updateTime = configSnapshot.snapshot.value;
            int? updateTimeSeconds;
            
            // Handle both timestamp formats (seconds or milliseconds)
            if (updateTime is int) {
              updateTimeSeconds = updateTime > 1000000000000 
                  ? updateTime ~/ 1000  // Milliseconds, convert to seconds
                  : updateTime;  // Already in seconds
            }
            
            // Verify: config was updated after we sent credentials AND SSID matches
            if (updateTimeSeconds != null && 
                updateTimeSeconds >= sentTimestampSeconds - 5 && // Allow 5 second tolerance
                actualConnectedSSID != null &&
                actualConnectedSSID.trim().toLowerCase() == ssid.trim().toLowerCase()) {
              
              // Config was updated recently and SSID matches - verify stability
              await Future.delayed(const Duration(seconds: 5));
              final verifyResult = await _checkESP32ConnectionWithSSID(ssid, showDialog: false);
              
              if (verifyResult['online'] as bool? ?? false &&
                  verifyResult['ssid']?.toString().trim().toLowerCase() == ssid.trim().toLowerCase()) {
                // Stable connection confirmed - ESP32 is online and SSID matches
                connectedToCorrectWiFi = true;
                break;
              }
            } else if (updateTimeSeconds != null && 
                      updateTimeSeconds < sentTimestampSeconds - 10) {
              // Config was NOT updated recently (more than 10 seconds before we sent)
              // This means ESP32 didn't process our new credentials
              // It's likely connected to old/default WiFi
              connectedToCorrectWiFi = false;
              break;
            }
          }
        } catch (e) {
          // Ignore config check errors, continue checking
        }
      }
      
      // Final check: if ESP32 is online but we couldn't verify correct connection
      if (esp32Online && !connectedToCorrectWiFi) {
        // ESP32 is online but either:
        // 1. SSID doesn't match (connected to different WiFi)
        // 2. Config wasn't updated (didn't process new credentials)
        connectedToCorrectWiFi = false;
      }
      
      // Close waiting dialog
      if (mounted && Navigator.canPop(context)) {
        Navigator.pop(context);
      }
      
      // Show final status with accurate information
      if (mounted) {
        _showConnectionStatusDialog(connectedToCorrectWiFi, ssid, actualConnectedSSID);
      }
      
    } catch (e) {
      _showErrorSnackbar("Failed to save: $e");
    } finally {
      setState(() => _isLoading = false);
    }
  }

  // Check if ESP32 successfully connected to new WiFi and verify SSID
  // Returns map with 'connected' (bool), 'ssid' (String?), and 'online' (bool) 
  // indicating which WiFi it's actually connected to
  // Uses ESP32's connectedSSID field which is updated in real-time
  Future<Map<String, dynamic>> _checkESP32ConnectionWithSSID(String expectedSSID, {bool showDialog = true}) async {
    try {
      // First, check if ESP32 is online and sending data
      DatabaseReference dataRef = FirebaseDatabase.instance.ref('energyMonitor');
      final dataSnapshot = await dataRef.once().timeout(
        const Duration(seconds: 4),
        onTimeout: () {
          throw TimeoutException("Data check timed out");
        },
      );
      
      // Check if ESP32 is sending sensor data (indicates it's online)
      bool isOnline = false;
      String? actualConnectedSSID;
      
      if (dataSnapshot.snapshot.exists && dataSnapshot.snapshot.value != null) {
        final data = dataSnapshot.snapshot.value;
        if (data is Map && data.isNotEmpty) {
          // Check if we have actual sensor data (not just config)
          isOnline = data.containsKey('volts') || 
                    data.containsKey('power') || 
                    data.containsKey('temperature');
          
          // Read the actual connected SSID from ESP32 (this is what ESP32 is actually connected to)
          actualConnectedSSID = data['connectedSSID']?.toString();
        }
      }
      
      if (!isOnline) {
        // ESP32 is not online yet
        return {'connected': false, 'ssid': null, 'online': false};
      }
      
      // ESP32 is online - check the actual connected SSID
      // This is the SSID ESP32 is actually connected to (written by ESP32 code)
      if (actualConnectedSSID == null || actualConnectedSSID.isEmpty) {
        // Fallback: check config SSID if connectedSSID not available yet
        DatabaseReference configRef = FirebaseDatabase.instance.ref('energyMonitor/config');
        try {
          final configSnapshot = await configRef.once().timeout(const Duration(seconds: 2));
          if (configSnapshot.snapshot.exists && configSnapshot.snapshot.value != null) {
            final config = configSnapshot.snapshot.value;
            if (config is Map) {
              actualConnectedSSID = config['wifiSSID']?.toString();
            }
          }
        } catch (e) {
          // Ignore config read errors
        }
      }
      
      // Verify if the actual connected SSID matches what user requested
      bool connectedToCorrectWiFi = (actualConnectedSSID != null && 
                                     actualConnectedSSID.trim().toLowerCase() == expectedSSID.trim().toLowerCase() &&
                                     isOnline);
      
      return {
        'connected': connectedToCorrectWiFi,
        'ssid': actualConnectedSSID,  // Return the actual connected SSID
        'online': isOnline,
      };
      
    } catch (e) {
      // Error checking - ESP32 not responding
      return {'connected': false, 'ssid': null, 'online': false};
    }
  }
  
  // Legacy method for backward compatibility
  Future<bool> _checkESP32Connection(String ssid, {bool showDialog = true}) async {
    final result = await _checkESP32ConnectionWithSSID(ssid, showDialog: showDialog);
    return result['connected'] as bool;
  }

  // Show dialog with ESP32 connection status
  void _showConnectionStatusDialog(bool connected, String expectedSSID, [String? actualSSID]) {
    // Determine the actual status
    bool connectedToDifferentWiFi = !connected && actualSSID != null && actualSSID.isNotEmpty;
    bool esp32OnlineButWrongSSID = actualSSID != null && 
                                   actualSSID.isNotEmpty && 
                                   actualSSID.trim().toLowerCase() != expectedSSID.trim().toLowerCase();
    
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            Icon(
              connected 
                  ? Icons.check_circle 
                  : connectedToDifferentWiFi 
                      ? Icons.warning_amber_rounded 
                      : Icons.error_outline,
              color: connected 
                  ? Colors.green 
                  : connectedToDifferentWiFi 
                      ? Colors.orange 
                      : Colors.red,
              size: 28,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                connected 
                    ? "WiFi Connected!" 
                    : connectedToDifferentWiFi 
                        ? "Connected to Different WiFi" 
                        : "Connection Failed",
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (connected) ...[
              Text(
                "ESP32 has successfully connected to:\n",
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
              ),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.green.withOpacity(0.1),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.green, width: 1),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.wifi, color: Colors.green, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        actualSSID ?? expectedSSID,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: Colors.green,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                "Your device is now online!",
                style: TextStyle(fontSize: 14),
              ),
            ] else if (connectedToDifferentWiFi && actualSSID != null) ...[
              Text(
                "ESP32 could not connect to:\n",
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
              ),
              Container(
                padding: const EdgeInsets.all(8),
                margin: const EdgeInsets.only(bottom: 8),
                decoration: BoxDecoration(
                  color: Colors.red.withOpacity(0.1),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  expectedSSID,
                  style: const TextStyle(fontSize: 14, color: Colors.red),
                ),
              ),
              const Text(
                "Instead, ESP32 is connected to:\n",
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
              ),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.orange.withOpacity(0.1),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.orange, width: 1),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.wifi, color: Colors.orange, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        actualSSID,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: Colors.orange,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                "This may be due to:\n• Incorrect password\n• WiFi not in range\n• Network issues",
                style: TextStyle(fontSize: 13, color: Colors.grey),
              ),
            ] else ...[
              Text(
                "ESP32 could not connect to:\n",
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
              ),
              Container(
                padding: const EdgeInsets.all(8),
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: Colors.red.withOpacity(0.1),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  expectedSSID,
                  style: const TextStyle(fontSize: 14, color: Colors.red),
                ),
              ),
              const Text(
                "Possible reasons:\n• Incorrect password\n• WiFi not in range\n• Network issues\n\nESP32 will try previous WiFi or default credentials.",
                style: TextStyle(fontSize: 13),
              ),
            ],
          ],
        ),
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.pop(context),
            style: ElevatedButton.styleFrom(
              backgroundColor: connected 
                  ? Colors.green 
                  : connectedToDifferentWiFi 
                      ? Colors.orange 
                      : Colors.red,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
            child: const Text("OK"),
          ),
        ],
      ),
    );
  }
// Save Timezone to Firebase Realtime Database
  Future<void> _saveTimezone(String timezone) async {
    Navigator.pop(context); // Close Bottom Sheet
    setState(() => _isLoading = true);

    try {
      DatabaseReference ref = FirebaseDatabase.instance.ref('energyMonitor/config');

      await ref.update({
        'gmtOffset': _convertTimezoneToOffset(timezone),
        'timezoneUpdated': ServerValue.timestamp,
      });

      // Save locally too
      final prefs = await SharedPreferences.getInstance();
      prefs.setString('timezone', timezone);

      setState(() => _selectedTimezone = timezone);

      _showSuccessSnackbar("Timezone updated in Realtime Database!");
    } catch (e) {
      _showErrorSnackbar("Failed to save timezone: $e");
    } finally {
      setState(() => _isLoading = false);
    }
  }

// Helper to convert selected timezone string to GMT offset in seconds
  int _convertTimezoneToOffset(String timezone) {
    switch (timezone) {
      case "PKT (UTC+5)":
        return 5 * 3600;
      case "IST (UTC+5:30)":
        return 5 * 3600 + 1800;
      case "EST (UTC-5)":
        return -5 * 3600;
      case "PST (UTC-8)":
        return -8 * 3600;
      case "GMT (UTC+0)":
        return 0;
      case "System Default":
        return 0; // Could be improved to detect system offset
      default:
        return 0;
    }
  }

  // Helper to Launch Email/Phone
  Future<void> _launchContact(String scheme, String path) async {
    final Uri launchUri = Uri(scheme: scheme, path: path);
    try {
      await launchUrl(launchUri);
    } catch (e) {
      debugPrint("Could not launch $scheme");
    }
  }

  // Logout Confirmation Dialog
  void _showLogoutConfirmation() {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text("Log Out", style: TextStyle(fontWeight: FontWeight.bold)),
        content: const Text("Are you sure you want to log out of your account?"),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text("Cancel", style: TextStyle(color: Colors.grey)),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(context); // Close the dialog
              AuthServices().signOut(context); // Perform the actual logout
            },
            child: Text("Log Out", style: TextStyle(color: EnergyTheme.primaryCyan, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final gradientColors = isDark
        ? EnergyTheme.darkGradient.colors
        : [
      EnergyTheme.primaryCyan,
      EnergyTheme.primaryCyan,
      const Color(0xffFFFFFF),
    ];

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: gradientColors,
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
        ),
      ),
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          title: Text(
            "Settings",
            style: TextStyle(
              color: isDark ? Colors.white : Colors.black,
              fontWeight: FontWeight.bold,
              fontSize: 20,
            ),
          ),
          centerTitle: true,
          backgroundColor: Colors.transparent,
          elevation: 0,
          leading: IconButton(
            icon: Icon(Icons.arrow_back, color: isDark ? Colors.white : Colors.black),
            onPressed: () => Navigator.pop(context),
          ),
        ),
        body: _isLoading
            ? const Center(child: CircularProgressIndicator(color: Colors.white))
            : SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(20, 10, 20, 30),
          child: Column(
            children: [
              const SizedBox(height: 20),
              _buildHeader("General"),
              _buildPremiumCard([
                _buildSwitchTile(
                  icon: Icons.dark_mode_rounded,
                  gradient: const [Color(0xFF2C3E50), Color(0xFF4CA1AF)],
                  title: "Dark Mode",
                  subtitle: "Switch theme",
                  value: _isDarkMode,
                  onChanged: (v) async {
                    setState(() => _isDarkMode = v);
                    await themeManager.toggleTheme(v);
                  },
                ),
                _buildDivider(),
                _buildNavTile(
                  icon: Icons.access_time_filled_rounded,
                  gradient: const [Color(0xFFFF512F), Color(0xFFDD2476)],
                  title: "Timezone",
                  subtitle: _selectedTimezone,
                  onTap: _showTimezonePicker,
                ),
                _buildDivider(),
                _buildNavTile(
                  icon: Icons.notifications_active_rounded,
                  gradient: const [Color(0xFFFF8008), Color(0xFFFFC837)],
                  title: "Notifications",
                  subtitle: "Manage alerts",
                  onTap: () {
                    Navigator.push(context, MaterialPageRoute(builder: (_) => const NotificationsScreen()));
                  },
                ),
              ]),
              const SizedBox(height: 30),
              _buildHeader("Hardware"),
              _buildPremiumCard([
                _buildNavTile(
                  icon: Icons.wifi_tethering,
                  gradient: [EnergyTheme.primaryCyan, EnergyTheme.primaryCyan.withOpacity(0.6)],
                  title: "Device Connection",
                  subtitle: "Setup ESP32 WiFi",
                  onTap: () => _showWifiBottomSheet(context),
                ),
              ]),
              const SizedBox(height: 30),
              _buildHeader("Support"),
              _buildPremiumCard([
                _buildNavTile(
                  icon: Icons.support_agent_rounded,
                  gradient: const [Color(0xFF11998e), Color(0xFF38ef7d)],
                  title: "Support Center",
                  subtitle: "Contact us",
                  onTap: () => _showContactSheet(context),
                ),
                _buildDivider(),
                _buildNavTile(
                  icon: Icons.live_help_rounded,
                  gradient: const [Color(0xFF8E2DE2), Color(0xFF4A00E0)],
                  title: "FAQs",
                  subtitle: "Common questions",
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SupportScreen())),
                ),
              ]),
              const SizedBox(height: 40),
              SizedBox(
                width: double.infinity,
                height: 55,
                child: ElevatedButton(
                  onPressed: _showLogoutConfirmation,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.black,
                    foregroundColor: Colors.white,
                    elevation: 5,
                    shadowColor: EnergyTheme.primaryCyan.withOpacity(0.4),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(15),
                    ),
                  ),
                  child: const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.logout_rounded),
                      SizedBox(width: 10),
                      Text(
                        'Log Out',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
            ],
          ),
        ),
      ),
    );
  }

  // ===================================================================
  // UI COMPONENTS (same as your code)
  // ===================================================================

  Widget _buildHeader(String title) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12, left: 10),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          title.toUpperCase(),
          style: TextStyle(
            color: isDark ? Colors.white.withOpacity(0.9) : Colors.white.withOpacity(0.9),
            fontSize: 12,
            fontWeight: FontWeight.w900,
            letterSpacing: 1.5,
          ),
        ),
      ),
    );
  }

  Widget _buildPremiumCard(List<Widget> children) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1E1E1E) : Colors.white,
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(
            color: isDark ? Colors.black.withOpacity(0.3) : Colors.black.withOpacity(0.1),
            blurRadius: 25,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Column(children: children),
    );
  }

  Widget _buildNavTile({
    required IconData icon,
    required List<Color> gradient,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(24),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
          child: Row(
            children: [
              _buildGradientIcon(icon, gradient),
              const SizedBox(width: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 16,
                        color: isDark ? Colors.white : Colors.black,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 13,
                        color: isDark ? Colors.grey.shade400 : Colors.grey,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: isDark ? Colors.grey.shade800 : Colors.grey.shade100,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.chevron_right_rounded,
                  color: isDark ? Colors.grey.shade400 : Colors.grey.shade600,
                  size: 20,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSwitchTile({
    required IconData icon,
    required List<Color> gradient,
    required String title,
    required String subtitle,
    required bool value,
    required Function(bool) onChanged,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      child: Row(
        children: [
          _buildGradientIcon(icon, gradient),
          const SizedBox(width: 18),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 16,
                    color: isDark ? Colors.white : Colors.black,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  subtitle,
                  style: TextStyle(
                    fontSize: 13,
                    color: isDark ? Colors.grey.shade400 : Colors.grey,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          Switch(
            value: value,
            activeColor: Colors.white,
            activeTrackColor: EnergyTheme.primaryCyan,
            inactiveThumbColor: Colors.white,
            inactiveTrackColor: isDark ? Colors.grey.shade700 : Colors.grey.shade300,
            onChanged: onChanged,
          )
        ],
      ),
    );
  }

  Widget _buildGradientIcon(IconData icon, List<Color> gradient) {
    return Container(
      width: 48, height: 48,
      decoration: BoxDecoration(
        gradient: LinearGradient(colors: gradient, begin: Alignment.topLeft, end: Alignment.bottomRight),
        borderRadius: BorderRadius.circular(16),
        boxShadow: [BoxShadow(color: gradient.first.withOpacity(0.3), blurRadius: 8, offset: const Offset(0, 4))],
      ),
      child: Icon(icon, color: Colors.white, size: 22),
    );
  }

  Widget _buildDivider() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.only(left: 86),
      child: Divider(
        height: 1,
        thickness: 1,
        color: isDark ? Colors.grey.shade800 : Colors.grey.shade200,
      ),
    );
  }

  void _showSuccessSnackbar(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: Colors.black.withOpacity(0.9),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.all(20),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        content: Row(children: [const Icon(Icons.check_circle, color: Colors.green), const SizedBox(width: 10), Text(message)]),
      ),
    );
  }

  void _showErrorSnackbar(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(backgroundColor: Colors.red, content: Text(message)));
  }

  // ===================================================================
  // BOTTOM SHEETS
  // ===================================================================

  void _showTimezonePicker() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (context) => Container(
        constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.8
        ),
        decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(30))
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              Container(
                  width: 50,
                  height: 5,
                  decoration: BoxDecoration(
                      color: Colors.grey.shade300,
                      borderRadius: BorderRadius.circular(10)
                  )
              ),
              const Padding(
                  padding: EdgeInsets.all(25),
                  child: Text(
                      "Select Timezone",
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900, color: Colors.black)
                  )
              ),
              ListView.separated(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: _timezones.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (context, index) {
                  bool isSelected = _selectedTimezone == _timezones[index];
                  return ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 30),
                    title: Text(
                        _timezones[index],
                        style: TextStyle(
                            fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                            color: isSelected ? EnergyTheme.primaryCyan : Colors.black87
                        )
                    ),
                    trailing: isSelected ? Icon(Icons.check_circle, color: EnergyTheme.primaryCyan) : null,
                    onTap: () async {
                      setState(() => _selectedTimezone = _timezones[index]);
                      await _saveTimezone(_timezones[index]);  // Save to Firebase & SharedPreferences
                    },
                  );
                },
              ),
              const SizedBox(height: 40),
            ],
          ),
        ),
      ),
    );
  }

  void _showWifiBottomSheet(BuildContext context) {
    final ssidController = TextEditingController();
    final passController = TextEditingController();
    bool obscureText = true;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
          child: Container(
            decoration: const BoxDecoration(color: Colors.white, borderRadius: BorderRadius.vertical(top: Radius.circular(30))),
            padding: const EdgeInsets.all(30),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(child: Container(width: 50, height: 5, decoration: BoxDecoration(color: Colors.grey.shade200, borderRadius: BorderRadius.circular(10)))),
                const SizedBox(height: 30),

                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(color: EnergyTheme.primaryCyan.withOpacity(0.1), borderRadius: BorderRadius.circular(12)),
                      child: Icon(Icons.wifi_find_rounded, color: EnergyTheme.primaryCyan, size: 28),
                    ),
                    const SizedBox(width: 15),
                    const Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text("Connect ESP32", style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: Colors.black)),
                        Text("Configure hardware internet", style: TextStyle(color: Colors.grey, fontSize: 12)),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 30),

                TextField(
                  controller: ssidController,
                  style: const TextStyle(color: Colors.black),
                  decoration: InputDecoration(
                    labelText: "WiFi SSID",
                    labelStyle: TextStyle(color: Colors.grey.shade600),
                    filled: true,
                    fillColor: Colors.grey.shade100,
                    enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide(color: Colors.grey.shade300)),
                    focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide(color: EnergyTheme.primaryCyan, width: 2)),
                    prefixIcon: Icon(Icons.router_rounded, color: Colors.grey.shade600),
                  ),
                ),
                const SizedBox(height: 15),
                TextField(
                  controller: passController,
                  obscureText: obscureText,
                  style: const TextStyle(color: Colors.black),
                  decoration: InputDecoration(
                    labelText: "WiFi Password",
                    labelStyle: TextStyle(color: Colors.grey.shade600),
                    filled: true,
                    fillColor: Colors.grey.shade100,
                    enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide(color: Colors.grey.shade300)),
                    focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide(color: EnergyTheme.primaryCyan, width: 2)),
                    prefixIcon: Icon(Icons.lock_rounded, color: Colors.grey.shade600),
                    suffixIcon: IconButton(
                      icon: Icon(obscureText ? Icons.visibility_rounded : Icons.visibility_off_rounded, color: Colors.grey.shade600),
                      onPressed: () => setState(() => obscureText = !obscureText),
                    ),
                  ),
                ),
                const SizedBox(height: 30),
                SizedBox(
                  width: double.infinity,
                  height: 55,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(backgroundColor: Colors.black, foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
                    onPressed: () => _saveWifiCredentials(ssidController.text, passController.text),
                    child: const Text("Save Configuration", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                  ),
                )
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showContactSheet(BuildContext context) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (context) => Container(
        decoration: const BoxDecoration(color: Colors.white, borderRadius: BorderRadius.vertical(top: Radius.circular(30))),
        padding: const EdgeInsets.all(30),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text("Support Center", style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: Colors.black)),
            const SizedBox(height: 20),
            ListTile(
              leading: const CircleAvatar(backgroundColor: Colors.blueAccent, child: Icon(Icons.email, color: Colors.white)),
              title: const Text("Email Us", style: TextStyle(fontWeight: FontWeight.bold)),
              subtitle: const Text("support@voltify.com"),
              onTap: () => _launchContact('mailto', 'support@voltify.com'),
            ),
            ListTile(
              leading: const CircleAvatar(backgroundColor: Colors.green, child: Icon(Icons.phone, color: Colors.white)),
              title: const Text("Call Us", style: TextStyle(fontWeight: FontWeight.bold)),
              subtitle: const Text("+92 300 1234567"),
              onTap: () => _launchContact('tel', '+923001234567'),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text("Close")),
            )
          ],
        ),
      ),
    );
  }
}

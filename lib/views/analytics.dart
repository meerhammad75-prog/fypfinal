import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:news_app/theme/energy_theme.dart';

// Class to store device usage history
class DeviceUsageHistory {
  final String deviceKey;
  final String deviceName;
  final double usageKWh;
  final DateTime timestamp;
  final Color color;

  DeviceUsageHistory({
    required this.deviceKey,
    required this.deviceName,
    required this.usageKWh,
    required this.timestamp,
    required this.color,
  });

  Map<String, dynamic> toJson() => {
    'deviceKey': deviceKey,
    'deviceName': deviceName,
    'usageKWh': usageKWh,
    'timestamp': timestamp.millisecondsSinceEpoch,
  };

  factory DeviceUsageHistory.fromJson(Map<String, dynamic> json) => DeviceUsageHistory(
    deviceKey: json['deviceKey'] ?? '',
    deviceName: json['deviceName'] ?? '',
    usageKWh: (json['usageKWh'] ?? 0.0).toDouble(),
    timestamp: DateTime.fromMillisecondsSinceEpoch(json['timestamp'] ?? 0),
    color: Colors.blue, // Will be set later
  );
}

class EnergyStatisticsScreen extends StatefulWidget {
  const EnergyStatisticsScreen({super.key});

  @override
  State<EnergyStatisticsScreen> createState() => _EnergyStatisticsScreenState();
}

class _EnergyStatisticsScreenState extends State<EnergyStatisticsScreen> {
  final dbRef = FirebaseDatabase.instanceFor(
    app: Firebase.app(),
    databaseURL: 'https://esp32energymonitor-934bb-default-rtdb.firebaseio.com'
  ).ref("energyMonitor");
  
  Timer? _trackingTimer;
  
  String _selectedPeriod = 'Day'; // Day, Week, Month
  Map<String, String> _savedNames = {};
  List<DeviceUsageHistory> _usageHistory = [];
  DateTime? _lastUpdateTime;
  Map<String, double> _lastEnergyReadings = {};
  Map<String, DateTime> _deviceLastOnTime = {};

  // Define a palette of colors to assign dynamically
  final List<Color> _colors = [
    const Color(0xFF2196F3), // Blue
    const Color(0xFF4CAF50), // Green
    const Color(0xFFE91E63), // Pink
    const Color(0xFFFF9800), // Orange
    const Color(0xFF9C27B0), // Purple
    const Color(0xFF00BCD4), // Cyan
    const Color(0xFFFFC107), // Amber
    const Color(0xFF795548), // Brown
  ];

  @override
  void initState() {
    super.initState();
    _initializeData();
  }

  Future<void> _initializeData() async {
    await _loadUsageHistory();
    await _loadDeviceNames();
    _startPeriodicTracking();
  }

  // Load device names from SharedPrefs
  Future<void> _loadDeviceNames() async {
    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getKeys();
    Map<String, String> loadedNames = {};
    for (String key in keys) {
      if (key.startsWith("relay")) {
        loadedNames[key] = prefs.getString(key) ?? "Device";
      }
    }
    setState(() {
      _savedNames = loadedNames;
    });
    // Start tracking after loading names
    _trackCurrentUsage();
  }

  // Load usage history from SharedPreferences
  Future<void> _loadUsageHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final String? historyJson = prefs.getString('usageHistory');
    if (historyJson != null) {
      final List<dynamic> decoded = jsonDecode(historyJson);
      setState(() {
        _usageHistory = decoded.map((item) => DeviceUsageHistory.fromJson(item)).toList();
        // Assign colors to devices
        Map<String, Color> deviceColors = {};
        int colorIndex = 0;
        for (var history in _usageHistory) {
          if (!deviceColors.containsKey(history.deviceKey)) {
            deviceColors[history.deviceKey] = _colors[colorIndex % _colors.length];
            colorIndex++;
          }
        }
        // Update colors in history
        _usageHistory = _usageHistory.map((h) {
          final updated = DeviceUsageHistory(
            deviceKey: h.deviceKey,
            deviceName: h.deviceName,
            usageKWh: h.usageKWh,
            timestamp: h.timestamp,
            color: deviceColors[h.deviceKey] ?? Colors.blue,
          );
          return updated;
        }).toList();
      });
    }
  }

  // Save usage history to SharedPreferences
  Future<void> _saveUsageHistory() async {
    final prefs = await SharedPreferences.getInstance();
    // Keep only last 90 days of history
    final cutoffDate = DateTime.now().subtract(const Duration(days: 90));
    final filteredHistory = _usageHistory.where((h) => h.timestamp.isAfter(cutoffDate)).toList();
    final String encoded = jsonEncode(filteredHistory.map((h) => h.toJson()).toList());
    await prefs.setString('usageHistory', encoded);
  }

  // Start periodic tracking of device usage
  void _startPeriodicTracking() {
    _trackingTimer?.cancel();
    // Track usage every 5 minutes
    _trackingTimer = Timer.periodic(const Duration(minutes: 5), (timer) {
      if (mounted) {
        _trackCurrentUsage();
      } else {
        timer.cancel();
      }
    });
  }

  @override
  void dispose() {
    _trackingTimer?.cancel();
    super.dispose();
  }

  // Track current usage and calculate consumption
  Future<void> _trackCurrentUsage() async {
    try {
      final snapshot = await dbRef.once();
      if (snapshot.snapshot.value == null) return;

      final data = Map<dynamic, dynamic>.from(snapshot.snapshot.value as Map);
      final double totalEnergy = double.tryParse(data["totalEnergyKWh"].toString()) ?? 0.0;
      final double currentPower = double.tryParse(data["power"].toString()) ?? 0.0;

      // Get all relay keys
      final List<String> relayKeys = data.keys
          .where((k) => k.toString().startsWith("relay") && !k.toString().contains("schedule"))
          .cast<String>()
          .toList();

      final now = DateTime.now();
      final activeDevices = <String>[];
      
      // Check which devices are on
      for (String key in relayKeys) {
        final deviceState = data[key].toString();
        if (deviceState == '1') {
          activeDevices.add(key);
          if (!_deviceLastOnTime.containsKey(key)) {
            _deviceLastOnTime[key] = now;
          }
        } else {
          _deviceLastOnTime.remove(key);
        }
      }

      if (activeDevices.isEmpty) return;

      // Calculate energy per device (distribute equally among active devices)
      final double energyPerDevice = currentPower / activeDevices.length / 1000.0; // Convert to kW
      final double hoursElapsed = _lastUpdateTime != null 
          ? now.difference(_lastUpdateTime!).inMinutes / 60.0 
          : 5.0 / 60.0; // Default to 5 minutes if first run

      // Calculate kWh consumed since last update
      final double kwhConsumed = energyPerDevice * hoursElapsed;

      // Update history for each active device
      for (String key in activeDevices) {
        final deviceName = _savedNames[key] ?? (key == "relay" ? "Main Device" : "Device ${_getRelayIndex(key)}");
        final deviceColor = _getDeviceColor(key);

        // Add usage entry
        setState(() {
          _usageHistory.add(DeviceUsageHistory(
            deviceKey: key,
            deviceName: deviceName,
            usageKWh: kwhConsumed,
            timestamp: now,
            color: deviceColor,
          ));
        });
      }

      _lastUpdateTime = now;
      _lastEnergyReadings['total'] = totalEnergy;
      await _saveUsageHistory();
    } catch (e) {
      debugPrint('Error tracking usage: $e');
    }
  }

  // Get color for device
  Color _getDeviceColor(String deviceKey) {
    final allDevices = _usageHistory.map((h) => h.deviceKey).toSet().toList();
    final index = allDevices.indexOf(deviceKey);
    if (index == -1) {
      return _colors[allDevices.length % _colors.length];
    }
    return _colors[index % _colors.length];
  }

  // Helper to sort relay keys
  int _getRelayIndex(String key) {
    if (key == 'relay') return 0;
    return int.tryParse(key.replaceAll('relay', '')) ?? 999;
  }

  // Get filtered usage history based on selected period
  Map<String, List<DeviceUsageHistory>> _getFilteredHistory() {
    final now = DateTime.now();
    DateTime startDate;

    switch (_selectedPeriod) {
      case 'Day':
        startDate = DateTime(now.year, now.month, now.day);
        break;
      case 'Week':
        startDate = now.subtract(Duration(days: now.weekday - 1));
        startDate = DateTime(startDate.year, startDate.month, startDate.day);
        break;
      case 'Month':
        startDate = DateTime(now.year, now.month, 1);
        break;
      default:
        startDate = DateTime(now.year, now.month, now.day);
    }

    final filtered = _usageHistory.where((h) => h.timestamp.isAfter(startDate)).toList();
    
    // Group by device
    final Map<String, List<DeviceUsageHistory>> grouped = {};
    for (var history in filtered) {
      if (!grouped.containsKey(history.deviceKey)) {
        grouped[history.deviceKey] = [];
      }
      grouped[history.deviceKey]!.add(history);
    }

    return grouped;
  }

  // Calculate total usage for a device in the selected period
  double _calculateDeviceUsage(List<DeviceUsageHistory> deviceHistory) {
    return deviceHistory.fold(0.0, (sum, history) => sum + history.usageKWh);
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
    final cardColor = isDark ? const Color(0xFF1E1E1E) : Colors.white;
    final textColor = isDark ? Colors.white : Colors.black87;
    final subTextColor = isDark ? Colors.grey.shade400 : Colors.grey.shade700;

    final filteredHistory = _getFilteredHistory();
    final deviceList = filteredHistory.keys.toList();

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: gradientColors,
        ),
      ),
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          title: Text(
            'Usage History',
            style: GoogleFonts.poppins(
              color: isDark ? Colors.white : Colors.black,
              fontWeight: FontWeight.bold,
              fontSize: 20,
            ),
          ),
          backgroundColor: Colors.transparent,
          elevation: 0,
          centerTitle: true,
          iconTheme: IconThemeData(color: isDark ? Colors.white : Colors.black),
        ),
        body: StreamBuilder(
          stream: dbRef.onValue,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return Center(child: CircularProgressIndicator(color: EnergyTheme.primaryCyan));
            }

            if (snapshot.hasError || !snapshot.hasData || snapshot.data?.snapshot.value == null) {
              return Center(child: Text("No Data Available", style: TextStyle(color: textColor)));
            }

            final data = Map<dynamic, dynamic>.from(snapshot.data!.snapshot.value as Map);
            final double totalEnergy = double.tryParse(data["totalEnergyKWh"].toString()) ?? 0.0;
            final double currentPower = double.tryParse(data["power"].toString()) ?? 0.0;

            // Get all devices (not just active ones)
            final List<String> relayKeys = data.keys
                .where((k) => k.toString().startsWith("relay") && !k.toString().contains("schedule"))
                .cast<String>()
                .toList();
            relayKeys.sort((a, b) => _getRelayIndex(a).compareTo(_getRelayIndex(b)));

            // Ensure all devices are in history
            for (String key in relayKeys) {
              if (!filteredHistory.containsKey(key)) {
                final deviceName = _savedNames[key] ?? (key == "relay" ? "Main Device" : "Device ${_getRelayIndex(key)}");
                filteredHistory[key] = [];
              }
            }

            return SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Time Period Selector
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: cardColor,
                        borderRadius: BorderRadius.circular(16),
                        boxShadow: [
                          BoxShadow(
                            color: isDark ? Colors.black.withOpacity(0.3) : Colors.black.withOpacity(0.1),
                            blurRadius: 10,
                            offset: const Offset(0, 5),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: ['Day', 'Week', 'Month'].map((period) {
                          final isSelected = _selectedPeriod == period;
                          return GestureDetector(
                            onTap: () => setState(() => _selectedPeriod = period),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                              decoration: BoxDecoration(
                                color: isSelected 
                                    ? EnergyTheme.primaryCyan 
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Text(
                                period,
                                style: GoogleFonts.poppins(
                                  color: isSelected 
                                      ? Colors.white 
                                      : textColor,
                                  fontWeight: isSelected 
                                      ? FontWeight.bold 
                                      : FontWeight.w500,
                                  fontSize: 14,
                                ),
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                    const SizedBox(height: 24),

                    // Summary Cards
                    Row(
                      children: [
                        Expanded(
                          child: _buildSummaryCard(
                            'Current Load',
                            '${(currentPower / 1000).toStringAsFixed(2)} kW',
                            EnergyTheme.amberGlow,
                            isDark,
                            cardColor,
                            textColor,
                            subTextColor,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: _buildSummaryCard(
                            'Total Energy',
                            '${totalEnergy.toStringAsFixed(2)} kWh',
                            EnergyTheme.primaryCyan,
                            isDark,
                            cardColor,
                            textColor,
                            subTextColor,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),

                    // Device Usage Bars
                    Text(
                      'Device Usage - $_selectedPeriod',
                      style: GoogleFonts.poppins(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        color: textColor,
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Individual device bars
                    if (relayKeys.isEmpty)
                      Center(
                        child: Padding(
                          padding: const EdgeInsets.all(32.0),
                          child: Text(
                            'No devices found',
                            style: TextStyle(color: subTextColor),
                          ),
                        ),
                      )
                    else
                      ...relayKeys.map((deviceKey) {
                        final deviceName = _savedNames[deviceKey] ?? 
                            (deviceKey == "relay" ? "Main Device" : "Device ${_getRelayIndex(deviceKey)}");
                        final deviceHistory = filteredHistory[deviceKey] ?? [];
                        final totalUsage = _calculateDeviceUsage(deviceHistory);
                        final deviceColor = _getDeviceColor(deviceKey);
                        final maxUsage = filteredHistory.values
                            .map((h) => _calculateDeviceUsage(h))
                            .fold(0.0, (a, b) => a > b ? a : b);
                        final maxBarHeight = maxUsage > 0 ? maxUsage : 1.0;

                        return Container(
                          margin: const EdgeInsets.only(bottom: 16),
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: cardColor,
                            borderRadius: BorderRadius.circular(16),
                            boxShadow: [
                              BoxShadow(
                                color: isDark ? Colors.black.withOpacity(0.3) : Colors.black.withOpacity(0.1),
                                blurRadius: 10,
                                offset: const Offset(0, 5),
                              ),
                            ],
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Row(
                                    children: [
                                      Container(
                                        width: 12,
                                        height: 12,
                                        decoration: BoxDecoration(
                                          color: deviceColor,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        deviceName,
                                        style: GoogleFonts.poppins(
                                          fontSize: 16,
                                          fontWeight: FontWeight.bold,
                                          color: textColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                  Text(
                                    '${totalUsage.toStringAsFixed(2)} kWh',
                                    style: GoogleFonts.poppins(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      color: EnergyTheme.primaryCyan,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 12),
                              // Bar Chart
                              Container(
                                height: 40,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(8),
                                  color: isDark ? Colors.grey.shade900 : Colors.grey.shade200,
                                ),
                                child: Stack(
                                  children: [
                                    FractionallySizedBox(
                                      widthFactor: (totalUsage / maxBarHeight).clamp(0.0, 1.0),
                                      child: Container(
                                        decoration: BoxDecoration(
                                          borderRadius: BorderRadius.circular(8),
                                          gradient: LinearGradient(
                                            colors: [
                                              deviceColor,
                                              deviceColor.withOpacity(0.7),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        );
                      }).toList(),

                    const SizedBox(height: 32),

                    // Comparative Bar Chart
                    Text(
                      'Usage Comparison - $_selectedPeriod',
                      style: GoogleFonts.poppins(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        color: textColor,
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Prepare data for comparison chart
                    if (relayKeys.isNotEmpty) ...[
                      Builder(
                        builder: (context) {
                          // Calculate usage for each device
                          final deviceUsages = relayKeys.map((deviceKey) {
                            final deviceName = _savedNames[deviceKey] ?? 
                                (deviceKey == "relay" ? "Main Device" : "Device ${_getRelayIndex(deviceKey)}");
                            final deviceHistory = filteredHistory[deviceKey] ?? [];
                            final totalUsage = _calculateDeviceUsage(deviceHistory);
                            final deviceColor = _getDeviceColor(deviceKey);
                            return {
                              'name': deviceName,
                              'usage': totalUsage,
                              'color': deviceColor,
                              'key': deviceKey,
                            };
                          }).toList();

                          // Find max usage for scaling
                          final maxUsage = deviceUsages
                              .map((d) => d['usage'] as double)
                              .fold(0.0, (a, b) => a > b ? a : b);
                          final chartMaxY = maxUsage > 0 ? maxUsage * 1.2 : 10.0;

                          return Container(
                            height: 300,
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: cardColor,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: isDark ? Colors.grey.shade800 : Colors.grey[200]!,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: isDark 
                                      ? Colors.black.withOpacity(0.3) 
                                      : Colors.black.withOpacity(0.1),
                                  blurRadius: 10,
                                  offset: const Offset(0, 5),
                                ),
                              ],
                            ),
                            child: deviceUsages.isEmpty
                                ? Center(
                                    child: Text(
                                      'No usage data available',
                                      style: TextStyle(color: subTextColor),
                                    ),
                                  )
                                : BarChart(
                                    BarChartData(
                                      alignment: BarChartAlignment.spaceAround,
                                      maxY: chartMaxY,
                                      barTouchData: BarTouchData(
                                        enabled: true,
                                        touchTooltipData: BarTouchTooltipData(
                                          tooltipBgColor: isDark 
                                              ? Colors.grey[900]! 
                                              : Colors.grey[800]!,
                                          tooltipRoundedRadius: 8,
                                          tooltipPadding: const EdgeInsets.all(8),
                                          getTooltipItem: (group, groupIndex, rod, rodIndex) {
                                            final device = deviceUsages[groupIndex];
                                            final usage = device['usage'] as double;
                                            return BarTooltipItem(
                                              '${device['name']}\n${usage.toStringAsFixed(2)} kWh',
                                              const TextStyle(
                                                color: Colors.white,
                                                fontWeight: FontWeight.bold,
                                              ),
                                            );
                                          },
                                        ),
                                      ),
                                      titlesData: FlTitlesData(
                                        show: true,
                                        rightTitles: const AxisTitles(
                                          sideTitles: SideTitles(showTitles: false),
                                        ),
                                        topTitles: const AxisTitles(
                                          sideTitles: SideTitles(showTitles: false),
                                        ),
                                        bottomTitles: AxisTitles(
                                          sideTitles: SideTitles(
                                            showTitles: true,
                                            getTitlesWidget: (value, meta) {
                                              if (value.toInt() >= 0 && 
                                                  value.toInt() < deviceUsages.length) {
                                                final device = deviceUsages[value.toInt()];
                                                return Padding(
                                                  padding: const EdgeInsets.only(top: 8),
                                                  child: SizedBox(
                                                    width: 60,
                                                    child: Text(
                                                      device['name'] as String,
                                                      style: TextStyle(
                                                        color: subTextColor,
                                                        fontSize: 10,
                                                        fontWeight: FontWeight.w600,
                                                      ),
                                                      textAlign: TextAlign.center,
                                                      maxLines: 2,
                                                      overflow: TextOverflow.ellipsis,
                                                    ),
                                                  ),
                                                );
                                              }
                                              return const Text('');
                                            },
                                            reservedSize: 50,
                                          ),
                                        ),
                                        leftTitles: AxisTitles(
                                          sideTitles: SideTitles(
                                            showTitles: true,
                                            reservedSize: 50,
                                            getTitlesWidget: (value, meta) {
                                              return Text(
                                                value.toInt().toString(),
                                                style: TextStyle(
                                                  color: subTextColor,
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w500,
                                                ),
                                              );
                                            },
                                          ),
                                        ),
                                      ),
                                      gridData: FlGridData(
                                        show: true,
                                        drawVerticalLine: false,
                                        horizontalInterval: chartMaxY / 5,
                                        getDrawingHorizontalLine: (value) {
                                          return FlLine(
                                            color: isDark 
                                                ? Colors.grey.shade800 
                                                : Colors.grey.shade300,
                                            strokeWidth: 1,
                                          );
                                        },
                                      ),
                                      borderData: FlBorderData(
                                        show: true,
                                        border: Border(
                                          bottom: BorderSide(
                                            color: isDark 
                                                ? Colors.grey.shade800 
                                                : Colors.grey[300]!,
                                            width: 1,
                                          ),
                                          left: BorderSide(
                                            color: isDark 
                                                ? Colors.grey.shade800 
                                                : Colors.grey[300]!,
                                            width: 1,
                                          ),
                                        ),
                                      ),
                                      barGroups: deviceUsages.asMap().entries.map((entry) {
                                        final index = entry.key;
                                        final device = entry.value;
                                        final usage = device['usage'] as double;
                                        final color = device['color'] as Color;
                                        
                                        return BarChartGroupData(
                                          x: index,
                                          barRods: [
                                            BarChartRodData(
                                              toY: usage,
                                              color: color,
                                              width: 24,
                                              borderRadius: const BorderRadius.vertical(
                                                top: Radius.circular(6),
                                              ),
                                              backDrawRodData: BackgroundBarChartRodData(
                                                show: true,
                                                toY: chartMaxY,
                                                color: isDark 
                                                    ? Colors.grey.shade900 
                                                    : Colors.grey.shade200,
                                              ),
                                            ),
                                          ],
                                        );
                                      }).toList(),
                                    ),
                                  ),
                          );
                        },
                      ),
                      const SizedBox(height: 16),

                      // Legend
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: isDark ? const Color(0xFF2C2C2C) : Colors.grey[50],
                          borderRadius: BorderRadius.circular(12),
                          boxShadow: [
                            BoxShadow(
                              color: isDark 
                                  ? Colors.black.withOpacity(0.2) 
                                  : Colors.black.withOpacity(0.05),
                              blurRadius: 8,
                              offset: const Offset(0, 3),
                            ),
                          ],
                        ),
                        child: Wrap(
                          spacing: 16,
                          runSpacing: 12,
                          children: relayKeys.map((deviceKey) {
                            final deviceName = _savedNames[deviceKey] ?? 
                                (deviceKey == "relay" ? "Main Device" : "Device ${_getRelayIndex(deviceKey)}");
                            final deviceHistory = filteredHistory[deviceKey] ?? [];
                            final totalUsage = _calculateDeviceUsage(deviceHistory);
                            final deviceColor = _getDeviceColor(deviceKey);
                            
                            return Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 12,
                                  height: 12,
                                  decoration: BoxDecoration(
                                    color: deviceColor,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  '$deviceName (${totalUsage.toStringAsFixed(2)} kWh)',
                                  style: GoogleFonts.poppins(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w500,
                                    color: textColor,
                                  ),
                                ),
                              ],
                            );
                          }).toList(),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildSummaryCard(
    String title,
    String value,
    Color accentColor,
    bool isDark,
    Color cardColor,
    Color textColor,
    Color subTextColor,
  ) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: isDark ? Colors.grey.shade800 : Colors.grey[200]!),
        boxShadow: [
          BoxShadow(
            color: isDark ? Colors.black.withOpacity(0.3) : Colors.black.withOpacity(0.05),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: GoogleFonts.poppins(
              fontSize: 12,
              color: subTextColor,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            value,
            style: GoogleFonts.poppins(
              fontSize: 16,
              fontWeight: FontWeight.bold,
              color: accentColor,
            ),
          ),
        ],
      ),
    );
  }
}

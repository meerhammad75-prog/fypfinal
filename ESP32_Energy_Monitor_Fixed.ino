#include <WiFi.h>
#include <FirebaseESP32.h>
#include <ArduinoJson.h>
#include <math.h>
#include <time.h>
#include <Wire.h>
#include <LiquidCrystal_I2C.h>
#include <OneWire.h>
#include <DallasTemperature.h>
#include <vector>
#include <Preferences.h>

#define DEFAULT_SSID "HUAWEI"
#define DEFAULT_PASS "sp-21358"

Preferences preferences;

// ---------------- FIREBASE ----------------
FirebaseData firebaseData;
FirebaseAuth auth;
FirebaseConfig config;
#define DATABASE_URL "https://esp32energymonitor-934bb-default-rtdb.firebaseio.com/"
#define API_KEY "AIzaSyBlYxJzWN9OmPJiA0-uQzpDg9k-eNQWXKw"
#define USER_EMAIL "esp32@example.com"
#define USER_PASSWORD "strongpassword123"

// ---------------- CONFIG VARIABLES ----------------
String wifiSSID = DEFAULT_SSID;
String wifiPassword = DEFAULT_PASS;
String previousWifiSSID = "";
String previousWifiPassword = "";
long gmtOffset_sec = 18000;
const int daylightOffset_sec = 0;
bool safeMode = false;  // Flag to enter safe mode if all WiFi fails

unsigned long wifiUpdated = 0;
unsigned long timezoneUpdated = 0;
String currentSSID = "";
bool wifiCredentialsChanged = false;

// ---------------- PINS ----------------
const int currentPin = 34;
const int voltagePin = 35;
const int pirPin = 25;
const int ledPin = 2;

// ---------------- RELAY LOGIC ----------------
#define RELAY_ON LOW
#define RELAY_OFF HIGH

struct RelayObject {
  int pin;
  String relayKey;
  String scheduleKey;
  bool active;
  int startH, startM;
  int stopH, stopM;
  bool currentState;
  bool autoDisabled;
};

std::vector<RelayObject> myRelays = {
  {27, "relay", "schedule", false, 18, 0, 6, 0, false, false},
  {26, "relay1", "schedule1", false, 18, 0, 6, 0, false, false}
};

// ---------------- SENSORS & CONFIG ----------------
const int sensitivity = 100;
float voltage_calibration = 38.5;
const float unitPrice = 30.0;

#define ONE_WIRE_BUS 4
OneWire oneWire(ONE_WIRE_BUS);
DallasTemperature sensors(&oneWire);
LiquidCrystal_I2C lcd(0x27, 16, 2);

// ---------------- VARIABLES ----------------
int zeroPointVoltage = 0;
int zeroPointCurrent = 0;
float totalEnergyKWh = 0.0;
unsigned long previousMillis = 0;

bool motionDetected = false;

unsigned long lcdTimer = 0;
unsigned long lastFBWrite = 0;
unsigned long lastScheduleLoad = 0; // Added for schedule periodic load

int lcdPage = 0;

const float TEMP_OFF_THRESHOLD = 30.0;
const float TEMP_RESTORE_THRESHOLD = 28.0;

// ---------------- HELPER FUNCTIONS ----------------
void checkMotion() {
  int pirState = digitalRead(pirPin);
  if (pirState == HIGH) {
    if (!motionDetected) Serial.println("Motion Detected!");
    motionDetected = true;
    digitalWrite(ledPin, HIGH);
  } else {
    if (motionDetected) Serial.println("No Motion");
    motionDetected = false;
    digitalWrite(ledPin, LOW);
  }
}

// Global flag to track token errors
bool tokenErrorDetected = false;
unsigned long lastTokenErrorTime = 0;

void tokenStatusCallback(TokenInfo info) {
  if (info.status == token_status_ready) {
    Serial.println("Firebase token ready.");
    tokenErrorDetected = false;  // Reset error flag on success
    lastTokenErrorTime = 0;  // Reset timer
  } else if (info.status == token_status_error) {
    Serial.printf("⚠️  Token error: %s\n", info.error.message.c_str());
    if (!tokenErrorDetected) {
      // First time detecting error - start timer
      tokenErrorDetected = true;
      lastTokenErrorTime = millis();
      Serial.println("⚠️  Firebase token error detected. Will attempt to reconnect to default WiFi if persistent.");
    }
  }
}

bool checkTimeWindow(int currentH, int currentM, int startH, int startM, int stopH, int stopM) {
  int currentMins = currentH * 60 + currentM;
  int startMins = startH * 60 + startM;
  int stopMins = stopH * 60 + stopM;
  // Check if the stop time is the next day (e.g., 22:00 to 06:00)
  if (startMins < stopMins) return (currentMins >= startMins && currentMins < stopMins);
  // Handle overnight schedules
  else return (currentMins >= startMins || currentMins < stopMins);
}

// ---------------- WIFI FUNCTIONS (FIXED) ----------------
// IMPORTANT: Flutter app saves to Firebase at path: energyMonitor/config
// Fields: wifiSSID, wifiPassword, updatedAt (ServerValue.timestamp)
// The ESP32 checks for 'updatedAt' field to detect changes

void loadWifiConfig() {
  static unsigned long lastCheckTime = 0;
  static int checkCounter = 0;
  static bool firstCheckDone = false;
  
  // Check every 1 second (more aggressive) to detect WiFi updates quickly
  if (millis() - lastCheckTime < 1000) {
    return;
  }
  lastCheckTime = millis();
  checkCounter++;
  
  if (!Firebase.ready()) {
    if (!firstCheckDone || checkCounter % 20 == 0) {  // Log more frequently
      Serial.println("[WiFi Check] Firebase not ready, cannot check WiFi config");
    }
    return;
  }
  
  // Log first successful check
  if (!firstCheckDone) {
    Serial.println("[WiFi Check] Firebase ready! Starting WiFi config monitoring...");
    Serial.printf("[WiFi Check] Current saved timestamp: %lu\n", wifiUpdated);
    Serial.println("[WiFi Check] Monitoring path: /energyMonitor/config/updatedAt");
    firstCheckDone = true;
  }

  // CORRECT PATHS - matching Flutter app
  String ssidPath = "/energyMonitor/config/wifiSSID";
  String passPath = "/energyMonitor/config/wifiPassword";
  String updatePath = "/energyMonitor/config/updatedAt";  // FIXED: was wifiUpdated, should be updatedAt

  unsigned long newUpdateTime = 0;
  
  // Check for WiFi update timestamp
  if (Firebase.getInt(firebaseData, updatePath.c_str())) {
    newUpdateTime = firebaseData.intData();
    
    // Debug: Print current state every 10 checks (every 10 seconds)
    if (checkCounter % 10 == 0) {
      Serial.printf("[WiFi Check #%d] Saved timestamp: %lu, Firebase timestamp: %lu\n", 
                    checkCounter, wifiUpdated, newUpdateTime);
    }
    
    // Check if WiFi config was updated from Flutter (only if timestamp is NEW and greater)
    if (newUpdateTime > wifiUpdated && newUpdateTime > 0) {
      Serial.println("\n========================================");
      Serial.println("*** NEW WiFi CONFIG DETECTED IN FIREBASE! ***");
      Serial.printf("Old timestamp: %lu, New timestamp: %lu\n", wifiUpdated, newUpdateTime);
      Serial.println("========================================");
      
      // Save current WiFi as previous before updating
      if (previousWifiSSID == "") {
        previousWifiSSID = wifiSSID;
        previousWifiPassword = wifiPassword;
        Serial.printf("Saving current WiFi as previous: %s\n", previousWifiSSID.c_str());
      } else {
        previousWifiSSID = wifiSSID;
        previousWifiPassword = wifiPassword;
        Serial.printf("Updating previous WiFi: %s\n", previousWifiSSID.c_str());
      }
      
      // Load new SSID from Firebase
      bool ssidLoaded = false;
      if (Firebase.getString(firebaseData, ssidPath.c_str())) {
        String newSSID = firebaseData.stringData();
        newSSID.trim();
        if (newSSID.length() > 0) {
          wifiSSID = newSSID;
          ssidLoaded = true;
          Serial.printf("New SSID loaded: %s\n", wifiSSID.c_str());
        } else {
          Serial.println("ERROR: New SSID is empty!");
        }
      } else {
        Serial.println("ERROR: Failed to read SSID from Firebase");
      }

      // Load new password from Firebase
      bool passLoaded = false;
      if (Firebase.getString(firebaseData, passPath.c_str())) {
        String newPassword = firebaseData.stringData();
        newPassword.trim();
        if (newPassword.length() > 0) {
          wifiPassword = newPassword;
          passLoaded = true;
          Serial.println("New WiFi Password loaded");
        } else {
          Serial.println("ERROR: New password is empty!");
        }
      } else {
        Serial.println("ERROR: Failed to read password from Firebase");
      }
      
      // Only trigger reboot if both SSID and password were loaded successfully
      if (ssidLoaded && passLoaded) {
        // Update timestamp and trigger reboot
        wifiUpdated = newUpdateTime;
        wifiCredentialsChanged = true;
        
        Serial.println("WiFi credentials updated successfully. Will reboot in loop()...");
        Serial.println("========================================");
      } else {
        Serial.println("ERROR: Failed to load WiFi credentials. Not rebooting.");
        Serial.println("========================================");
      }
    }
  } else {
    // If timestamp read fails, log more frequently
    if (checkCounter % 10 == 0) {
      Serial.printf("[WiFi Check #%d] Warning: Failed to read 'updatedAt' from Firebase path: %s\n", 
                    checkCounter, updatePath.c_str());
      Serial.println("Make sure Flutter app has saved WiFi config with 'updatedAt' field.");
    }
  }
}

void loadTimezoneConfig() {
  if (!Firebase.ready()) return;

  String offsetPath = "/energyMonitor/config/gmtOffset";
  String updatePath = "/energyMonitor/config/timezoneUpdated";

  if (Firebase.getInt(firebaseData, updatePath.c_str())) {
    unsigned long newUpdateTime = firebaseData.intData();
    if (newUpdateTime > timezoneUpdated) {
      timezoneUpdated = newUpdateTime;
      if (Firebase.getInt(firebaseData, offsetPath.c_str())) {
        long newOffset = firebaseData.intData();
        if (newOffset != gmtOffset_sec) {
          gmtOffset_sec = newOffset;
          configTime(gmtOffset_sec, daylightOffset_sec, "pool.ntp.org");
          Serial.printf("Timezone updated: GMT offset = %ld seconds\n", gmtOffset_sec);
        }
      }
    }
  }
}

bool connectToWiFi(const String &ssidToUse, const String &passToUse, int maxAttempts = 8, unsigned long timeout_ms = 6000) {
  Serial.print("Connecting to WiFi: "); 
  Serial.println(ssidToUse);
  
  WiFi.disconnect(true); 
  delay(50);  // Reduced from 100ms
  WiFi.mode(WIFI_STA);
  WiFi.begin(ssidToUse.c_str(), passToUse.c_str());

  int attempts = 0;
  unsigned long start = millis();
  
  while (WiFi.status() != WL_CONNECTED && attempts < maxAttempts && (millis() - start) < timeout_ms) {
    delay(300);  // Reduced from 500ms to 300ms for faster checking
    Serial.print("."); 
    attempts++;
  }

  if (WiFi.status() == WL_CONNECTED) {
    Serial.println("\nWiFi Connected! IP: " + WiFi.localIP().toString());
    currentSSID = ssidToUse;
    wifiCredentialsChanged = false;
    saveWiFiCredentials(wifiSSID, wifiPassword);
    return true;
  } else {
    Serial.println("\nWiFi Connection Failed!");
    return false;
  }
}

// NEW FUNCTION: Try connecting with retry logic (2 attempts)
bool connectToWiFiWithRetry(const String &ssidToUse, const String &passToUse, int retryCount = 2) {
  for (int attempt = 1; attempt <= retryCount; attempt++) {
    Serial.printf("WiFi Connection Attempt %d of %d\n", attempt, retryCount);
    
    if (connectToWiFi(ssidToUse, passToUse)) {
      return true;
    }
    
    if (attempt < retryCount) {
      Serial.println("Retrying in 1 second...");
      delay(1000);  // Reduced from 2000ms to 1000ms
    }
  }
  
  return false;
}

void saveWiFiCredentials(String ssid, String password) {
  preferences.begin("wifi", false);
  preferences.putString("ssid", ssid);
  preferences.putString("pass", password);
  preferences.putString("prev_ssid", previousWifiSSID);
  preferences.putString("prev_pass", previousWifiPassword);
  preferences.putULong64("wifiUpdated", wifiUpdated);  // Save timestamp
  preferences.end();
  Serial.println("WiFi credentials saved to preferences");
}

void loadWiFiCredentials() {
  preferences.begin("wifi", true);
  wifiSSID = preferences.getString("ssid", DEFAULT_SSID);
  wifiPassword = preferences.getString("pass", DEFAULT_PASS);
  previousWifiSSID = preferences.getString("prev_ssid", "");
  previousWifiPassword = preferences.getString("prev_pass", "");
  wifiUpdated = preferences.getULong64("wifiUpdated", 0);  // Load saved timestamp
  preferences.end();
  Serial.printf("Loaded WiFi: %s\n", wifiSSID.c_str());
  Serial.printf("Loaded wifiUpdated timestamp: %lu\n", wifiUpdated);
}

// ---------------- RELAY & FIREBASE HELPERS ----------------
/**
 * @brief Loads the schedule configuration (active, start/stop times) for all relays from Firebase.
 * Uses the correct keys: startHour, startMin, stopHour, stopMin.
 */
void loadRelaySchedules() {
  if (!Firebase.ready()) return;

  for (int i = 0; i < myRelays.size(); i++) {
    String basePath = "/energyMonitor/" + myRelays[i].scheduleKey + "/";

    // Read active flag
    if (Firebase.getBool(firebaseData, (basePath + "active").c_str())) {
      myRelays[i].active = firebaseData.boolData();
    }
    
    // Read start hour
    if (Firebase.getInt(firebaseData, (basePath + "startHour").c_str())) {
      myRelays[i].startH = firebaseData.intData();
    }
    // Read start minute
    if (Firebase.getInt(firebaseData, (basePath + "startMin").c_str())) {
      myRelays[i].startM = firebaseData.intData();
    }
    // Read stop hour
    if (Firebase.getInt(firebaseData, (basePath + "stopHour").c_str())) {
      myRelays[i].stopH = firebaseData.intData();
    }
    // Read stop minute
    if (Firebase.getInt(firebaseData, (basePath + "stopMin").c_str())) {
      myRelays[i].stopM = firebaseData.intData();
    }
  }
}

/**
 * @brief Determines the desired state of a relay, prioritizing the schedule if active.
 */
bool decideDesiredRelayState(int idx, const struct tm &t) {
  bool desiredState = false;

  // 1. Schedule Control (Priority 1)
  if (myRelays[idx].active) {
    desiredState = checkTimeWindow(t.tm_hour, t.tm_min,
                                   myRelays[idx].startH, myRelays[idx].startM,
                                   myRelays[idx].stopH, myRelays[idx].stopM);
  } 
  // 2. Manual/Firebase Override (Priority 2, only if schedule is NOT active)
  else { 
    String relayPath = "/energyMonitor/" + myRelays[idx].relayKey;
    // Default to the current hardware state if Firebase is not ready or fails to read
    desiredState = myRelays[idx].currentState; 
    if(Firebase.ready() && Firebase.getInt(firebaseData, relayPath.c_str())) {
      int fbState = firebaseData.intData();
      desiredState = (fbState == 1);
    }
  }

  // 3. Auto-Disable Override (Highest Priority)
  if (myRelays[idx].autoDisabled) desiredState = false;

  return desiredState;
}

// ---------------- SETUP ----------------
void setup() {
  Serial.begin(115200); 
  delay(1000);
  
  Serial.println("\n========================================");
  Serial.println("ESP32 Energy Monitor Starting...");
  Serial.println("========================================");

  // Initialize flags
  wifiCredentialsChanged = false;
  safeMode = false;

  pinMode(currentPin, INPUT);
  pinMode(voltagePin, INPUT);
  pinMode(pirPin, INPUT);
  pinMode(ledPin, OUTPUT);

  for (int i=0; i<myRelays.size(); i++) {
    pinMode(myRelays[i].pin, OUTPUT);
    digitalWrite(myRelays[i].pin, RELAY_OFF);
    myRelays[i].currentState = false;
    myRelays[i].autoDisabled = false;
  }

  lcd.init(); lcd.backlight(); lcd.clear();
  lcd.setCursor(0,0); lcd.print("System Init...");

  sensors.begin();

  loadWiFiCredentials();

  // FIXED WiFi Connection Logic with Retry
  // After reboot from new WiFi update, this will try the NEW WiFi first (2 attempts)
  // If new WiFi fails, it will try previous, then default

  Serial.println("Attempting WiFi connection...");
  Serial.printf("Trying SSID: %s\n", wifiSSID.c_str());
  
  // Try current saved credentials first (2 attempts) - This will be the NEW WiFi if just updated
  if (connectToWiFiWithRetry(wifiSSID, wifiPassword, 2)) {
    Serial.println("Connected using saved credentials");
  } 
  // Try previous credentials if available (2 attempts)
  else if (previousWifiSSID != "" && connectToWiFiWithRetry(previousWifiSSID, previousWifiPassword, 2)) {
    // Success: Revert to previous
    wifiSSID = previousWifiSSID;
    wifiPassword = previousWifiPassword;
    saveWiFiCredentials(wifiSSID, wifiPassword);
    Serial.println("Reverted to previous WiFi credentials.");
  } 
  // Try hardcoded defaults (2 attempts)
  else if (connectToWiFiWithRetry(DEFAULT_SSID, DEFAULT_PASS, 2)) {
    // Success: Revert to hardcoded
    wifiSSID = DEFAULT_SSID;
    wifiPassword = DEFAULT_PASS;
    saveWiFiCredentials(wifiSSID, wifiPassword);
    Serial.println("Reverted to hardcoded WiFi credentials.");
  } 
  // If all failed, enter safe mode
  else {
    safeMode = true;
    Serial.println("All WiFi credentials failed. Entering safe mode.");
    Serial.println("Send 'reset' via Serial to clear preferences and restart.");
  }

  // Proceed with NTP/Firebase setup only if not in safe mode
  if (!safeMode) {
    configTime(gmtOffset_sec, daylightOffset_sec, "pool.ntp.org");
    struct tm timeinfo;
    int ntpWait = 0;
    // Waiting for NTP time (max 2 seconds, 3-4 attempts only)
    while(!getLocalTime(&timeinfo) && ntpWait < 4){ 
      delay(500); ntpWait++;
    }
    
    if (!getLocalTime(&timeinfo)) {
      Serial.println("NTP sync failed initially. Will retry in background.");
    } else {
      Serial.println("NTP time synchronized successfully.");
    }

    config.database_url = DATABASE_URL;
    config.api_key = API_KEY;
    config.token_status_callback = tokenStatusCallback;
    auth.user.email = USER_EMAIL;
    auth.user.password = USER_PASSWORD;

    Firebase.begin(&config, &auth);
    Firebase.reconnectWiFi(true);

    lcd.setCursor(0,1); lcd.print("Loading Config...");
    int waitFB = 0;
    while (!Firebase.ready() && waitFB < 30) { 
      delay(500); Serial.print("."); waitFB++; 
    }
    if (Firebase.ready()) {
      Serial.println("Firebase is ready. Loading configurations...");
      loadWifiConfig();  // Check for WiFi updates immediately
      loadTimezoneConfig();
      loadRelaySchedules();
      lastScheduleLoad = millis();
      
      // If WiFi config changed during setup, we'll handle it in loop()
      if (wifiCredentialsChanged) {
        Serial.println("WiFi config changed detected in setup(). Will reboot in loop().");
      }
    } else {
      Serial.println("Warning: Firebase not ready in setup()");
    }

    lcd.setCursor(0,1); lcd.print("Calibrating...");
    long totalV=0, totalC=0;
    for(int i=0;i<2000;i++){ 
      totalV+=analogRead(voltagePin); 
      totalC+=analogRead(currentPin); 
      delay(1); 
    }
    zeroPointVoltage = totalV/2000; 
    zeroPointCurrent = totalC/2000;

    if (Firebase.ready() && Firebase.getFloat(firebaseData, "/energyMonitor/totalEnergyKWh"))
      totalEnergyKWh = firebaseData.floatData();

    previousMillis = millis();
    lcd.clear();
    Serial.println("Setup Complete!");
  }
}

// ---------------- FIREBASE UPDATE ----------------
void updateFirebaseData(float finalVolts, float finalAmps, float power, float totalEnergyKWh, float bill, float tempC, bool motionDetected){
  if(Firebase.ready()){
    Firebase.setFloat(firebaseData,"/energyMonitor/volts",finalVolts);
    Firebase.setFloat(firebaseData,"/energyMonitor/current",finalAmps);
    Firebase.setFloat(firebaseData,"/energyMonitor/power",power);
    Firebase.setFloat(firebaseData,"/energyMonitor/totalEnergyKWh",totalEnergyKWh);
    Firebase.setFloat(firebaseData,"/energyMonitor/bill",bill);
    Firebase.setFloat(firebaseData,"/energyMonitor/temperature",tempC);
    Firebase.setInt(firebaseData,"/energyMonitor/motion",motionDetected?1:0);
    
    // Write currently connected WiFi SSID to Firebase so Flutter app can read it
    if (WiFi.status() == WL_CONNECTED && currentSSID.length() > 0) {
      Firebase.setString(firebaseData, "/energyMonitor/connectedSSID", currentSSID);
    }
  }
}

// ---------------- RELAY UPDATE ----------------
void updateRelaysInstantly() {
    struct tm t;
    // Check if time is available before proceeding
    if (!getLocalTime(&t)) {
      return;
    }

    for (int i = 0; i < myRelays.size(); i++) {
      bool desiredState = decideDesiredRelayState(i, t);

      if (desiredState != myRelays[i].currentState) {
        digitalWrite(myRelays[i].pin, desiredState ? RELAY_ON : RELAY_OFF);
        myRelays[i].currentState = desiredState;

        // Update Firebase state (using c_str() for robustness)
        if(Firebase.ready()) {
          String relayPath = "/energyMonitor/" + myRelays[i].relayKey;
          Firebase.setInt(firebaseData, relayPath.c_str(), desiredState ? 1 : 0);
        }
        Serial.printf("Relay %d state changed to: %s\n", i, desiredState ? "ON" : "OFF");
      }
    }
}

// ---------------- LOOP ----------------
void loop() {
  unsigned long currentMillisLoop = millis();

  if (safeMode) {
    // Safe mode: Blink LED and skip WiFi/Firebase operations
    static unsigned long lastBlink = 0;
    if (millis() - lastBlink > 500) {  // Blink every 500ms
      digitalWrite(ledPin, !digitalRead(ledPin));
      lastBlink = millis();
    }
    Serial.println("Safe mode active. All WiFi failed. Send 'reset' via Serial to clear preferences and restart.");

    // Check for serial command to reset
    if (Serial.available()) {
      String cmd = Serial.readStringUntil('\n'); cmd.trim();
      if (cmd == "reset") {
        preferences.begin("wifi", false);
        preferences.clear();  // Clear all WiFi prefs
        preferences.end();
        Serial.println("Preferences cleared. Restarting...");
        esp_restart();
      }
    }
    return;  // Skip rest of loop
  }

  checkMotion();

  // Check WiFi connection status and reconnect if disconnected
  static unsigned long lastWiFiCheck = 0;
  if (millis() - lastWiFiCheck > 5000) {  // Check every 5 seconds
    lastWiFiCheck = millis();
    
    if (WiFi.status() != WL_CONNECTED) {
      Serial.println("\n========================================");
      Serial.println("WiFi DISCONNECTED! Attempting reconnection...");
      Serial.println("========================================");
      lcd.clear();
      lcd.print("WiFi Reconnect...");
      
      bool reconnected = false;
      
      // Try current saved credentials first (2 attempts)
      Serial.printf("Attempt 1: Trying current WiFi (%s)...\n", wifiSSID.c_str());
      if (connectToWiFiWithRetry(wifiSSID, wifiPassword, 2)) {
        Serial.println("WiFi reconnected using current credentials!");
        reconnected = true;
      } 
      // Try previous credentials if available (2 attempts)
      else if (previousWifiSSID != "" && previousWifiSSID != wifiSSID) {
        Serial.printf("Attempt 2: Trying previous WiFi (%s)...\n", previousWifiSSID.c_str());
        if (connectToWiFiWithRetry(previousWifiSSID, previousWifiPassword, 2)) {
          // Success: Revert to previous
          wifiSSID = previousWifiSSID;
          wifiPassword = previousWifiPassword;
          saveWiFiCredentials(wifiSSID, wifiPassword);
          Serial.println("WiFi reconnected using previous credentials!");
          reconnected = true;
        }
      }
      // Try hardcoded defaults (2 attempts)
      if (!reconnected) {
        Serial.printf("Attempt 3: Trying default WiFi (%s)...\n", DEFAULT_SSID);
        if (connectToWiFiWithRetry(DEFAULT_SSID, DEFAULT_PASS, 2)) {
          // Success: Revert to hardcoded
          wifiSSID = DEFAULT_SSID;
          wifiPassword = DEFAULT_PASS;
          saveWiFiCredentials(wifiSSID, wifiPassword);
          Serial.println("WiFi reconnected using default credentials!");
          reconnected = true;
        }
      }
      
      if (reconnected) {
        lcd.clear();
        lcd.print("WiFi Connected!");
        lcd.setCursor(0, 1);
        lcd.print(WiFi.localIP().toString());
        delay(2000);
        Serial.println("WiFi reconnection successful. Resuming operations.");
      } else {
        Serial.println("All WiFi reconnection attempts failed. Will retry in 5 seconds.");
        lcd.clear();
        lcd.print("WiFi Failed");
        lcd.setCursor(0, 1);
        lcd.print("Retry in 5s...");
      }
      Serial.println("========================================\n");
    }
  }

  // Check for Firebase token errors and connection issues
  // If token error persists for more than 10 seconds, try reconnecting to default WiFi
  static unsigned long lastTokenErrorCheck = 0;
  if (tokenErrorDetected && lastTokenErrorTime > 0 && (millis() - lastTokenErrorCheck > 2000)) {  // Check every 2 seconds
    lastTokenErrorCheck = millis();
    
    // If token error persists for more than 10 seconds, try default WiFi
    unsigned long errorDuration = millis() - lastTokenErrorTime;
    if (errorDuration > 10000) {
      Serial.println("\n========================================");
      Serial.println("⚠️  Persistent Firebase token error detected!");
      Serial.printf("Error duration: %lu seconds\n", errorDuration / 1000);
      Serial.println("Attempting to reconnect to default WiFi...");
      Serial.println("========================================");
      
      // Try connecting to default WiFi
      bool wasConnected = (WiFi.status() == WL_CONNECTED);
      if (wasConnected) {
        Serial.println("Disconnecting from current WiFi...");
        WiFi.disconnect(true);
        delay(300);  // Reduced from 1000ms to 300ms
      }
      
      Serial.printf("Attempting to connect to default WiFi: %s\n", DEFAULT_SSID);
      if (connectToWiFiWithRetry(DEFAULT_SSID, DEFAULT_PASS, 2)) {
        // Successfully connected to default WiFi
        wifiSSID = DEFAULT_SSID;
        wifiPassword = DEFAULT_PASS;
        saveWiFiCredentials(wifiSSID, wifiPassword);
        currentSSID = DEFAULT_SSID;
        tokenErrorDetected = false;  // Reset error flag
        lastTokenErrorTime = 0;  // Reset timer
        
        // Reinitialize Firebase
        Serial.println("Reinitializing Firebase...");
        Firebase.begin(&config, &auth);
        Firebase.reconnectWiFi(true);
        
        // Wait a bit for Firebase to initialize (reduced from 2000ms)
        delay(1000);
        
        Serial.println("Successfully reconnected to default WiFi and reinitialized Firebase.");
        Serial.println("========================================\n");
      } else {
        Serial.println("Failed to connect to default WiFi. Will retry in 10 seconds.");
        Serial.println("========================================\n");
        lastTokenErrorTime = millis();  // Reset timer to retry in 10 seconds
      }
    }
  }
  
  // Also check if Firebase is persistently not ready (connection lost) - alternative detection method
  static unsigned long lastFirebaseCheck = 0;
  static unsigned long firebaseNotReadyStart = 0;
  if (WiFi.status() == WL_CONNECTED && (millis() - lastFirebaseCheck > 3000)) {  // Check every 3 seconds
    lastFirebaseCheck = millis();
    
    if (!Firebase.ready()) {
      if (firebaseNotReadyStart == 0) {
        firebaseNotReadyStart = millis();
        Serial.println("⚠️  Firebase not ready - monitoring connection...");
      } else {
        unsigned long notReadyDuration = millis() - firebaseNotReadyStart;
        if (notReadyDuration > 15000) {  // Reduced from 30 to 15 seconds
          // Firebase not ready for 15 seconds - treat as connection lost
          Serial.println("\n========================================");
          Serial.println("⚠️  Firebase connection lost for 15+ seconds!");
          Serial.printf("Duration: %lu seconds\n", notReadyDuration / 1000);
          Serial.println("Attempting to reconnect to default WiFi...");
          Serial.println("========================================");
          
          firebaseNotReadyStart = 0;  // Reset
          tokenErrorDetected = true;  // Set flag
          if (lastTokenErrorTime == 0) {
            lastTokenErrorTime = millis();
          }
          
          // Try connecting to default WiFi
          if (WiFi.status() == WL_CONNECTED) {
            WiFi.disconnect(true);
            delay(300);  // Reduced from 1000ms to 300ms
          }
          
          if (connectToWiFiWithRetry(DEFAULT_SSID, DEFAULT_PASS, 2)) {
            wifiSSID = DEFAULT_SSID;
            wifiPassword = DEFAULT_PASS;
            saveWiFiCredentials(wifiSSID, wifiPassword);
            currentSSID = DEFAULT_SSID;
            tokenErrorDetected = false;
            lastTokenErrorTime = 0;
            
            // Reinitialize Firebase
            Firebase.begin(&config, &auth);
            Firebase.reconnectWiFi(true);
            delay(1000);  // Reduced from 2000ms to 1000ms
            
            Serial.println("Successfully reconnected to default WiFi.");
            Serial.println("========================================\n");
          } else {
            Serial.println("Failed to connect to default WiFi.");
            Serial.println("========================================\n");
          }
        }
      }
    } else {
      // Firebase is ready - reset the timer
      if (firebaseNotReadyStart > 0) {
        Serial.println("✓ Firebase connection restored.");
      }
      firebaseNotReadyStart = 0;
    }
  }

  // Check for WiFi updates from Firebase (checks every 1 second internally)
  // This MUST be called every loop iteration to detect WiFi changes from Flutter
  // Only check if WiFi is connected
  if (WiFi.status() == WL_CONNECTED) {
    loadWifiConfig();
  }
  
  // IMMEDIATE REBOOT when new WiFi detected - must be checked right after loadWifiConfig()
  if (wifiCredentialsChanged) {
    Serial.println("\n========================================");
    Serial.println("REBOOTING DUE TO NEW WIFI CREDENTIALS");
    Serial.printf("New SSID: %s\n", wifiSSID.c_str());
    Serial.printf("New Password length: %d\n", wifiPassword.length());
    Serial.printf("Updated timestamp: %lu\n", wifiUpdated);
    Serial.println("========================================\n");
    
    // Save new credentials to preferences before reboot (includes timestamp)
    saveWiFiCredentials(wifiSSID, wifiPassword);
    
    // Display on LCD
    lcd.clear(); 
    lcd.print("WiFi Update...");
    lcd.setCursor(0, 1);
    lcd.print("Rebooting...");
    
    // Small delay to ensure preferences are saved and LCD shows message
    delay(1500);
    
    // Force disconnect WiFi before reboot
    WiFi.disconnect(true);
    delay(200);
    
    // Reboot immediately
    Serial.flush();
    delay(100);
    esp_restart();
    while(1) { delay(1000); }  // Should never reach here, but wait if it does
  }

  // Only load configs if WiFi is connected
  if (WiFi.status() == WL_CONNECTED) {
    loadTimezoneConfig();

    // --- Periodic Relay Schedule Load (every 3 seconds for instant response) ---
    if (currentMillisLoop - lastScheduleLoad > 3000) {
      loadRelaySchedules();
      lastScheduleLoad = currentMillisLoop;
    }
  }

  // --- Update relays instantly (where scheduling happens) ---
  updateRelaysInstantly();

  // --- READ VOLTAGE & CURRENT (FIXED) ---
  float sumV=0, sumI=0; 
  int sampleCount=0;
  unsigned long start=millis();
  
  while(millis()-start<200){
    checkMotion();
    int rawV = analogRead(voltagePin);
    int rawI = analogRead(currentPin);
    long shiftedV = rawV-zeroPointVoltage;
    long shiftedI = rawI-zeroPointCurrent;
    sumV += shiftedV*shiftedV;
    sumI += shiftedI*shiftedI;
    sampleCount++;
  }
  
  float rmsV = sqrt(sumV/sampleCount);
  float finalVolts = rmsV*(voltage_calibration/100.0);
  float rmsI = sqrt(sumI/sampleCount); 
  float currentVolts = (rmsI*3.3)/4095.0;
  float finalAmps = (currentVolts*1000)/sensitivity;
  
  if(finalVolts<120){ 
    finalVolts=0; 
    finalAmps=0; 
  } 
  if(finalAmps<0.20) finalAmps=0;

  float power = finalVolts*finalAmps;
  float dt = (currentMillisLoop-previousMillis)/1000.0;
  previousMillis=currentMillisLoop;
  if(power>0) totalEnergyKWh+=(power*dt)/3600000.0;
  float bill = totalEnergyKWh*unitPrice;

  // --- READ TEMPERATURE ---
  static unsigned long lastTempRead=0; 
  static float tempC=0;
  if(millis()-lastTempRead>2000){ 
    sensors.requestTemperatures(); 
    tempC=sensors.getTempCByIndex(0); 
    lastTempRead=millis(); 
  }

  // --- AUTO-OFF relay1 if temp high (Temperature Safety Override) ---
  if(myRelays.size()>1){
    if(tempC>TEMP_OFF_THRESHOLD && myRelays[1].currentState && !myRelays[1].autoDisabled){
      // Turn off relay and set autoDisabled flag
      digitalWrite(myRelays[1].pin,RELAY_OFF); 
      myRelays[1].currentState=false; 
      myRelays[1].autoDisabled=true;
      if(Firebase.ready()) Firebase.setInt(firebaseData,"/energyMonitor/relay1",0);
      Serial.println("Relay 1 Auto-Disabled due to High Temperature!");
    }
    if(myRelays[1].autoDisabled && tempC<=TEMP_RESTORE_THRESHOLD){
      // Restore functionality
      struct tm tRestore; 
      if (getLocalTime(&tRestore)) {
        myRelays[1].autoDisabled=false;
        bool desiredState = decideDesiredRelayState(1,tRestore);
        digitalWrite(myRelays[1].pin,desiredState?RELAY_ON:RELAY_OFF);
        myRelays[1].currentState=desiredState;
        if(Firebase.ready()) Firebase.setInt(firebaseData,"/energyMonitor/relay1",desiredState?1:0);
        Serial.println("Relay 1 Auto-Disabled removed. State restored.");
      }
    }
  }

  // --- SERIAL PRINT ---
  Serial.printf("V:%.0f I:%.2f P:%.1fWh E:%.4f Bill:%.2f T:%.1f Motion:%d\n",
                finalVolts, finalAmps, power, totalEnergyKWh, bill, tempC, motionDetected);

  // --- FIREBASE UPDATE every 5 seconds (only if WiFi connected) ---
  if(currentMillisLoop - lastFBWrite > 5000){
    if (WiFi.status() == WL_CONNECTED) {
      // Check if Firebase is ready before updating
      if (Firebase.ready()) {
        updateFirebaseData(finalVolts, finalAmps, power, totalEnergyKWh, bill, tempC, motionDetected);
        tokenErrorDetected = false;  // Reset error flag on successful update
      } else {
        // Firebase not ready - might be token error
        static unsigned long lastFirebaseErrorLog = 0;
        if (millis() - lastFirebaseErrorLog > 10000) {  // Log every 10 seconds
          Serial.println("⚠️  Firebase not ready - connection may be lost");
          lastFirebaseErrorLog = millis();
        }
      }
    } else {
      Serial.println("Skipping Firebase update - WiFi disconnected");
    }
    lastFBWrite = currentMillisLoop;
  }

  // --- LCD DISPLAY ---
  if(currentMillisLoop-lcdTimer>2000){
    lcd.clear();
    struct tm tDisplay;
    bool timeOk = getLocalTime(&tDisplay);
    switch(lcdPage){
      case 0: lcd.print("T:"); lcd.print(tempC,1); lcd.print((char)223); lcd.print("C "); lcd.print(motionDetected?"Mot:Y":"Mot:N"); break;
      case 1: lcd.print("V:"); lcd.print(finalVolts,0); lcd.print("V "); lcd.print("I:"); lcd.print(finalAmps,2); lcd.print("A"); break;
      case 2: lcd.print("P:"); lcd.print(power,1); lcd.print("W"); break;
      case 3: lcd.print("Units:"); lcd.print(totalEnergyKWh,3); break;
      case 4: 
        if (timeOk) {
          lcd.printf("Time: %02d:%02d", tDisplay.tm_hour, tDisplay.tm_min);
        } else {
          lcd.print("Time Sync Fail!");
        }
        break;
      case 5: lcd.print("R0:"); lcd.print(myRelays[0].currentState?"ON":"OFF"); lcd.print(" R1:"); lcd.print(myRelays[1].currentState?"ON":"OFF"); break;
      case 6: 
        if (WiFi.status() == WL_CONNECTED) {
          lcd.print("WiFi: Connected");
          lcd.setCursor(0, 1);
          lcd.print(WiFi.localIP().toString());
        } else {
          lcd.print("WiFi: Disconnected");
          lcd.setCursor(0, 1);
          lcd.print("Reconnecting...");
        }
        break;
    }
    // Adjusted page count to 7 (added WiFi status page)
    lcdPage=(lcdPage+1)%7; 
    lcdTimer=currentMillisLoop;
  }

  // --- SERIAL COMMANDS ---
  if(Serial.available()){
    String cmd=Serial.readStringUntil('\n'); cmd.trim();
    // Serial commands update Firebase, which then dictates the hardware state (if schedule is inactive)
    if(cmd=="on"){ 
      if(Firebase.ready()) Firebase.setInt(firebaseData,"/energyMonitor/relay",1); 
    } else if(cmd=="off"){ 
      if(Firebase.ready()) Firebase.setInt(firebaseData,"/energyMonitor/relay",0); 
    } else if(cmd=="status"){ 
      Serial.printf("Relay0:%d Relay1:%d\n",myRelays[0].currentState,myRelays[1].currentState); 
    } else {
      Serial.println("Unknown command.");
    }
  }
}

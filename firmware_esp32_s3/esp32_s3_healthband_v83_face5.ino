#include <Wire.h>
#include <math.h>
#include <time.h>
#include <sys/time.h>
#include <WiFi.h>
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include "esp_sntp.h"
#include "MAX30105.h"           // Module MAX30102 nền đen
#include "heartRate.h"
#include <Adafruit_MLX90614.h>
#include <Arduino_GFX_Library.h>
#include <lvgl.h>

// ===================== BLE & FLASH =====================
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include <Preferences.h>

#include "watch_ui.h"

// ===================== CẤU HÌNH CHÂN MẠCH ESP32-S3-N16R8 =====================
#define TFT_BLK         17
#define TFT_CS          21
#define TFT_DC          14
#define TFT_RES         47
#define TFT_SDA         13      // MOSI
#define TFT_SCL         12      // SCLK

#define I2C_SDA         8
#define I2C_SCL         9

#define PIN_BTN_ENTER   11      // Menu/Option: Chọn | Health/Clock: Tắt còi, giữ 2s reset bước
#define PIN_BTN_SELECT  10      // Menu/History/Option: Di chuyển con trỏ | Clock: Tắt/bật màn
#define PIN_BTN_MODE    7       // Clock: Giữ 2s vào Menu | Trang khác: Bấm nhanh quay lại
#define PIN_BTN_SOS     15      // Bấm giữ 1.5s: Bật/tắt báo động khẩn cấp SOS
#define PIN_T_VOLT      4       // Cầu chia áp pin 100k/100k
#define PIN_BZ1         16      // Còi piezo BZ1

// ===================== CẤU HÌNH NIST INTERNET TIME SERVERS (NTP) =====================
// Nguồn: https://tf.nist.gov/tf-cgi/servers.cgi
// - Địa chỉ xoay vòng toàn cầu: time.nist.gov (+ 2 máy chủ dự phòng NIST)
// - Tuân thủ quy định NIST: KHÔNG gửi truy vấn dày hơn 1 lần mỗi 4 giây
// - Múi giờ Việt Nam (UTC+7): chuỗi POSIX "ICT-7"
static const char* kTzVietnam  = "ICT-7";
static const char* kNtpServer1 = "time.nist.gov";
static const char* kNtpServer2 = "time-a-g.nist.gov";
static const char* kNtpServer3 = "time-a-wwv.nist.gov";

// ===================== DANH SÁCH WI-FI CÓ MẬT KHẨU ĐÃ LƯU =====================
// Ưu tiên kết nối trước Wi-Fi mở (OPEN). Có thể thêm nhiều mạng bằng cách thêm dòng mới.
struct KnownWifi {
  const char* ssid;
  const char* pass;
};
const KnownWifi kKnownNetworks[] = {
  { "YOUR_WIFI_SSID_1", "YOUR_WIFI_PASS_1" },
  { "YOUR_WIFI_SSID_2", "YOUR_WIFI_PASS_2" }
};

// ===================== BLE UUID (GIỮ NGUYÊN 100% CHO APP FLUTTER) =====================
#define HR_SERVICE_UUID      BLEUUID((uint16_t)0x180D)
#define HR_MEASUREMENT_UUID  BLEUUID((uint16_t)0x2A37)

#define HEALTH_SERVICE_UUID  "7a1c0001-5d3e-4b7a-9c1e-2f6b8a4d9e10"
#define HEALTH_DATA_UUID     "7a1c0002-5d3e-4b7a-9c1e-2f6b8a4d9e10"
#define HEALTH_CONFIG_UUID   "7a1c0003-5d3e-4b7a-9c1e-2f6b8a4d9e10"
#define HEALTH_SYNC_UUID     "7a1c0004-5d3e-4b7a-9c1e-2f6b8a4d9e10"

BLEServer*         pServer     = nullptr;
BLECharacteristic* hrChar      = nullptr;
BLECharacteristic* healthChar  = nullptr;
BLECharacteristic* configChar  = nullptr;
BLECharacteristic* syncChar    = nullptr;
volatile bool deviceConnected  = false;
volatile bool syncRequested    = false;
volatile bool uiDirty          = false;   // Báo loop() cập nhật LVGL an toàn luồng
volatile bool remoteResetSteps = false;   // App yêu cầu reset số bước (BLE hoặc Firebase)
volatile bool sosInfoPending   = false;   // Có dữ liệu tên chủ + liên hệ khẩn mới cần lưu/cập nhật UI
String        sosInfoRaw       = "";      // Định dạng: "TenChu\nTenKhach1|SDT1\nTenKhach2|SDT2"
char          sosPendingBuf[256] = "";
char          sosBleRxBuf[256]   = "";
size_t        sosBleRxLen        = 0;
portMUX_TYPE  sosInfoMux         = portMUX_INITIALIZER_UNLOCKED;
Preferences prefs;

// ===================== ĐỐI TƯỢNG & NGƯỠNG =====================
struct ProfileThresholds {
  const char* label;
  int   hrLowWarn, hrHighWarn, hrLowAlert, hrHighAlert;
  int   spo2Warn, spo2Alert;
  float tempLowAlert, tempLowWarn, tempHighWarn, tempHighAlert;
};

const ProfileThresholds kProfiles[3] = {
  { "TRUONG THANH",  60, 100, 50, 120, 95, 92, 35.0f, 36.0f, 37.5f, 38.0f },
  { "VAN DONG VIEN", 40, 160, 35, 185, 94, 90, 35.0f, 35.8f, 38.0f, 39.5f },
  { "NGUOI CAO TUOI",55, 100, 50, 110, 95, 93, 35.2f, 36.0f, 37.2f, 37.8f },
};
volatile uint8_t profileIdx = 0;

enum Severity { SEV_NORMAL = 0, SEV_CAUTION = 1, SEV_DANGER = 2 };

enum ActivityState : uint8_t {
  ACT_IDLE = 0,
  ACT_WALK,
  ACT_JOG,
  ACT_SPRINT,
  ACT_FALL
};

enum FallFsmState : uint8_t {
  FALL_IDLE = 0,
  FALL_FREEFALL,
  FALL_POST_WAIT,   // Chờ 0.8s sau va đập để hết nảy cơ học
  FALL_CONFIRM,     // Theo dõi bất động 2.0s
  FALL_TRIGGERED
};

struct ImuSample {
  float ax, ay, az; // Đơn vị g
  float gx, gy, gz; // Đơn vị deg/s
  float aMag;       // |a| (g)
  float gMag;       // |omega| (deg/s)
};

struct FirebaseSnapshot {
  int      bpm;
  int      spo2;
  float    tempC;
  int      steps;
  uint8_t  activity;
  bool     fingerOn;
  bool     warmedUp;
  uint8_t  profileIdx;
  bool     sos;
  bool     fall;
  int64_t  updatedAtMs;
};

// ===================== MÀN HÌNH GC9A01 + LVGL 8.3.11 =====================
Arduino_DataBus *bus = new Arduino_ESP32SPI(TFT_DC, TFT_CS, TFT_SCL, TFT_SDA, GFX_NOT_DEFINED);
Arduino_GFX *gfx     = new Arduino_GC9A01(bus, TFT_RES, 0 /* rotation */, true /* IPS */);

static lv_disp_draw_buf_t drawBuf;
static lv_color_t lvBuf1[240 * 40];

void myDispFlush(lv_disp_drv_t *disp, const lv_area_t *area, lv_color_t *color_p) {
  uint32_t w = (area->x2 - area->x1 + 1);
  uint32_t h = (area->y2 - area->y1 + 1);
  gfx->draw16bitRGBBitmap(area->x1, area->y1, (uint16_t *)&color_p->full, w, h);
  lv_disp_flush_ready(disp);
}

const int kBrightLevels[3] = { 100, 60, 25 };
uint8_t brightIdx = 0;
bool screenOn = true;

void applyBacklight() {
  uint8_t duty = screenOn ? (uint8_t)(kBrightLevels[brightIdx] * 255 / 100) : 0;
  ledcWrite(TFT_BLK, duty);
}

// ===================== QUẢN LÝ WIFI KHÔNG CHẶN + NIST NTP =====================
enum WifiState : uint8_t {
  WIFI_ST_OFF = 0,
  WIFI_ST_SCANNING,
  WIFI_ST_CONNECTING,
  WIFI_ST_CONNECTED,
  WIFI_ST_COOLDOWN
};

volatile bool      wifiEnabled        = true;
volatile WifiState wifiState          = WIFI_ST_OFF;
unsigned long wifiStateStartMs   = 0;
unsigned long wifiCooldownMs     = 15000;
String        wifiTargetSsid     = "";
String        wifiSavedSsid      = "";
String        wifiSavedPass      = "";

struct FailedAp {
  String        ssid;
  unsigned long untilMs;
};
const int kMaxFailedAps = 6;
FailedAp failedAps[kMaxFailedAps];

struct ScannedAp {
  char   ssid[33];
  int8_t rssi;
  bool   isOpen;
};
const int     kMaxScannedAps      = 12;
ScannedAp     scannedAps[kMaxScannedAps];
int           scannedApCount      = 0;
bool          wifiUiScanning      = false;
unsigned long wifiUiScanStartMs   = 0;
char          wifiUiNotice[28]    = "";
unsigned long wifiUiNoticeUntilMs = 0;

void cacheWifiScanResults(int n) {
  scannedApCount = 0;
  for (int i = 0; i < n; i++) {
    String ssid = WiFi.SSID(i);
    if (ssid.length() == 0) continue;
    int8_t rssi = (int8_t)constrain(WiFi.RSSI(i), -127, 0);
    bool isOpen = (WiFi.encryptionType(i) == WIFI_AUTH_OPEN);

    // Gộp trùng SSID (mạng Mesh), giữ sóng mạnh hơn
    int exist = -1;
    for (int j = 0; j < scannedApCount; j++) {
      if (ssid == scannedAps[j].ssid) { exist = j; break; }
    }
    if (exist >= 0) {
      if (rssi > scannedAps[exist].rssi) {
        scannedAps[exist].rssi   = rssi;
        scannedAps[exist].isOpen = isOpen;
      }
      continue;
    }

    if (scannedApCount < kMaxScannedAps) {
      int idx = scannedApCount++;
      strncpy(scannedAps[idx].ssid, ssid.c_str(), sizeof(scannedAps[idx].ssid) - 1);
      scannedAps[idx].ssid[sizeof(scannedAps[idx].ssid) - 1] = '\0';
      scannedAps[idx].rssi   = rssi;
      scannedAps[idx].isOpen = isOpen;
    } else {
      int weakest = 0;
      for (int j = 1; j < scannedApCount; j++) {
        if (scannedAps[j].rssi < scannedAps[weakest].rssi) weakest = j;
      }
      if (rssi > scannedAps[weakest].rssi) {
        strncpy(scannedAps[weakest].ssid, ssid.c_str(), sizeof(scannedAps[weakest].ssid) - 1);
        scannedAps[weakest].ssid[sizeof(scannedAps[weakest].ssid) - 1] = '\0';
        scannedAps[weakest].rssi   = rssi;
        scannedAps[weakest].isOpen = isOpen;
      }
    }
  }
  // Sắp xếp mạnh -> yếu
  for (int i = 0; i < scannedApCount - 1; i++) {
    for (int j = i + 1; j < scannedApCount; j++) {
      if (scannedAps[j].rssi > scannedAps[i].rssi) {
        ScannedAp tmp = scannedAps[i];
        scannedAps[i] = scannedAps[j];
        scannedAps[j] = tmp;
      }
    }
  }
}

void setWifiUiNotice(const char* msg, unsigned long durMs = 2500UL) {
  strncpy(wifiUiNotice, msg, sizeof(wifiUiNotice) - 1);
  wifiUiNotice[sizeof(wifiUiNotice) - 1] = '\0';
  wifiUiNoticeUntilMs = millis() + durMs;
  uiDirty = true;
}

void startWifiUiRefreshScan() {
  if (!wifiEnabled || wifiState == WIFI_ST_SCANNING || wifiUiScanning) return;
  WiFi.mode(WIFI_STA);
  WiFi.scanDelete();
  int res = WiFi.scanNetworks(true /* async */, false /* show_hidden */);
  if (res == WIFI_SCAN_RUNNING) {
    wifiUiScanning    = true;
    wifiUiScanStartMs = millis();
    uiDirty = true;
    Serial.println("[WIFI] Lam moi danh sach mang 2.4GHz...");
  }
}

void connectToWifiManual(const char* ssid, const char* pass) {
  if (!wifiEnabled || !ssid || ssid[0] == '\0') return;
  if (wifiState == WIFI_ST_CONNECTED && WiFi.status() == WL_CONNECTED && wifiTargetSsid == ssid) {
    setWifiUiNotice("Da ket noi mang nay", 1800UL);
    return;
  }
  for (int i = 0; i < kMaxFailedAps; i++) {
    if (failedAps[i].ssid == ssid) failedAps[i].ssid = "";
  }
  wifiUiScanning   = false;
  WiFi.scanDelete();
  WiFi.mode(WIFI_STA);
  WiFi.disconnect(false, false);
  wifiTargetSsid   = ssid;
  wifiState        = WIFI_ST_CONNECTING;
  wifiStateStartMs = millis();
  if (pass && pass[0] != '\0') WiFi.begin(ssid, pass);
  else                         WiFi.begin(ssid);
  Serial.printf("[WIFI] Ket noi thu cong: %s\n", ssid);
  uiDirty = true;
}

volatile bool ntpSynced          = false;
volatile bool ntpJustSyncedLog   = false;
unsigned long lastNtpConfigMs    = 0;

void onNtpTimeSync(struct timeval *tv) {
  (void)tv;
  ntpSynced        = true;
  ntpJustSyncedLog = true;
  uiDirty          = true;
}

bool isSsidBlocked(const String& ssid, unsigned long now) {
  for (int i = 0; i < kMaxFailedAps; i++) {
    if (failedAps[i].ssid.length() > 0 && failedAps[i].ssid == ssid) {
      if ((long)(failedAps[i].untilMs - now) > 0) return true;
      failedAps[i].ssid = "";
    }
  }
  return false;
}

void blockSsidTemporarily(const String& ssid, unsigned long durationMs = 180000UL) {
  if (ssid.length() == 0) return;
  unsigned long until = millis() + durationMs;
  int freeSlot = 0;
  for (int i = 0; i < kMaxFailedAps; i++) {
    if (failedAps[i].ssid == ssid) { failedAps[i].untilMs = until; return; }
    if (failedAps[i].ssid.length() == 0) freeSlot = i;
  }
  failedAps[freeSlot].ssid    = ssid;
  failedAps[freeSlot].untilMs = until;
}

void startNistNtpSync() {
  unsigned long now = millis();
  // Khóa tối thiểu 60 giây giữa các lần kích hoạt đồng bộ (đảm bảo xa giới hạn 4s của NIST)
  if (lastNtpConfigMs != 0 && (now - lastNtpConfigMs < 60000UL)) return;
  lastNtpConfigMs = now;

  sntp_set_time_sync_notification_cb(onNtpTimeSync);
  configTzTime(kTzVietnam, kNtpServer1, kNtpServer2, kNtpServer3);
  Serial.println("[NTP] Da gui yeu cau dong bo gio tu NIST (time.nist.gov, UTC+7)");
}

void startAsyncWifiScan() {
  wifiUiScanning = false;
  WiFi.mode(WIFI_STA);
  WiFi.setAutoReconnect(false);
  WiFi.scanDelete();
  int res = WiFi.scanNetworks(true /* async */, false /* show_hidden */);
  wifiStateStartMs = millis();
  if (res == WIFI_SCAN_RUNNING) {
    wifiState = WIFI_ST_SCANNING;
    Serial.println("[WIFI] Dang quet mang 2.4GHz khong chan...");
  } else {
    wifiState = WIFI_ST_COOLDOWN;
    wifiCooldownMs = 10000;
  }
  uiDirty = true;
}

void setWifiEnabled(bool enable, bool saveToFlash = true) {
  wifiEnabled = enable;
  if (saveToFlash) prefs.putBool("wifi_en", wifiEnabled);

  if (!wifiEnabled) {
    wifiUiScanning = false;
    scannedApCount = 0;
    WiFi.scanDelete();
    WiFi.disconnect(true, false);
    WiFi.mode(WIFI_OFF);
    wifiState      = WIFI_ST_OFF;
    wifiTargetSsid = "";
    Serial.println("[WIFI] Da TAT Wi-Fi (tiet kiem pin)");
  } else {
    Serial.println("[WIFI] Da BAT Wi-Fi -> quet WIFI ACE5 / mang da luu / mang mo");
    startAsyncWifiScan();
  }
  uiDirty = true;
}

void updateWifiManager() {
  unsigned long now = millis();
  if (wifiUiNotice[0] != '\0' && (long)(wifiUiNoticeUntilMs - now) <= 0) {
    wifiUiNotice[0] = '\0';
    uiDirty = true;
  }
  if (!wifiEnabled) return;

  if (wifiUiScanning) {
    int n = WiFi.scanComplete();
    if (n >= 0) {
      cacheWifiScanResults(n);
      WiFi.scanDelete();
      wifiUiScanning = false;
      uiDirty = true;
    } else if (n != WIFI_SCAN_RUNNING || (now - wifiUiScanStartMs > 12000UL)) {
      WiFi.scanDelete();
      wifiUiScanning = false;
      uiDirty = true;
    }
  }

  if (wifiState == WIFI_ST_SCANNING) {
    int n = WiFi.scanComplete();
    if (n == WIFI_SCAN_RUNNING) {
      if (now - wifiStateStartMs > 12000UL) {
        WiFi.scanDelete();
        wifiState = WIFI_ST_COOLDOWN;
        wifiCooldownMs = 15000;
        uiDirty = true;
      }
      return;
    }

    if (n <= 0) {
      scannedApCount = 0;
      WiFi.scanDelete();
      wifiState = WIFI_ST_COOLDOWN;
      wifiStateStartMs = now;
      wifiCooldownMs = 15000;
      Serial.println("[WIFI] Khong thay mang 2.4GHz nao, cho quet lai...");
      uiDirty = true;
      return;
    }

    cacheWifiScanResults(n);

    // Ưu tiên 1: Mạng đã lưu trong Flash (nếu có)
    // Ưu tiên 2: Mạng bảo mật khai báo trong kKnownNetworks[] (WIFI ACE5)
    // Ưu tiên 3: Tự động chọn Wi-Fi KHÔNG MẬT KHẨU (WIFI_AUTH_OPEN) mạnh nhất
    String bestSsid = "";
    String bestPass = "";
    int    bestRssi = -120;
    int    bestPrio = 99;

    Serial.printf("[WIFI] Tim thay %d mang 2.4GHz:\n", n);
    for (int i = 0; i < n; i++) {
      String ssid = WiFi.SSID(i);
      int    rssi = WiFi.RSSI(i);
      wifi_auth_mode_t auth = WiFi.encryptionType(i);
      if (ssid.length() == 0) continue;

      if (i < 8) {
        Serial.printf("  - %s (%d dBm, %s)\n",
                      ssid.c_str(), rssi, (auth == WIFI_AUTH_OPEN) ? "OPEN" : "SECURED");
      }

      if (rssi < -92 || isSsidBlocked(ssid, now)) continue;

      if (wifiSavedSsid.length() > 0 && ssid == wifiSavedSsid) {
        if (bestPrio > 1 || (bestPrio == 1 && rssi > bestRssi)) {
          bestPrio = 1; bestSsid = ssid; bestPass = wifiSavedPass; bestRssi = rssi;
        }
        continue;
      }

      bool matchedKnown = false;
      for (size_t k = 0; k < sizeof(kKnownNetworks) / sizeof(kKnownNetworks[0]); k++) {
        if (kKnownNetworks[k].ssid[0] != '\0' && ssid == kKnownNetworks[k].ssid) {
          matchedKnown = true;
          if (bestPrio > 2 || (bestPrio == 2 && rssi > bestRssi)) {
            bestPrio = 2; bestSsid = ssid; bestPass = kKnownNetworks[k].pass; bestRssi = rssi;
          }
          break;
        }
      }
      if (matchedKnown) continue;

      if (auth == WIFI_AUTH_OPEN) {
        if (bestPrio > 3 || (bestPrio == 3 && rssi > bestRssi)) {
          bestPrio = 3; bestSsid = ssid; bestPass = ""; bestRssi = rssi;
        }
      }
    }

    WiFi.scanDelete();

    if (bestSsid.length() > 0) {
      wifiTargetSsid   = bestSsid;
      wifiState        = WIFI_ST_CONNECTING;
      wifiStateStartMs = now;
      Serial.printf("[WIFI] Dang ket noi %s (%d dBm, uu tien %d)...\n",
                    bestSsid.c_str(), bestRssi, bestPrio);
      if (bestPass.length() > 0) WiFi.begin(bestSsid.c_str(), bestPass.c_str());
      else                       WiFi.begin(bestSsid.c_str());
    } else {
      wifiState        = WIFI_ST_COOLDOWN;
      wifiStateStartMs = now;
      wifiCooldownMs   = 20000;
      Serial.println("[WIFI] Khong thay WIFI ACE5 hay mang mo (OPEN), quet lai sau 20s.");
    }
    uiDirty = true;
    return;
  }

  if (wifiState == WIFI_ST_CONNECTING) {
    if (WiFi.status() == WL_CONNECTED) {
      wifiState        = WIFI_ST_CONNECTED;
      wifiStateStartMs = now;
      Serial.printf("[WIFI] Da ket noi: %s | IP: %s\n",
                    wifiTargetSsid.c_str(), WiFi.localIP().toString().c_str());
      startNistNtpSync();
      uiDirty = true;
    } else if (now - wifiStateStartMs >= 15000UL) {
      Serial.printf("[WIFI] Het thoi gian ket noi %s -> tam bo qua 1 phut\n", wifiTargetSsid.c_str());
      blockSsidTemporarily(wifiTargetSsid, 60000UL);
      WiFi.disconnect();
      wifiState        = WIFI_ST_COOLDOWN;
      wifiStateStartMs = now;
      wifiCooldownMs   = 5000;
      uiDirty = true;
    }
    return;
  }

  if (wifiState == WIFI_ST_CONNECTED) {
    if (WiFi.status() != WL_CONNECTED) {
      Serial.println("[WIFI] Mat ket noi Wi-Fi, cho quet lai...");
      wifiState        = WIFI_ST_COOLDOWN;
      wifiStateStartMs = now;
      wifiCooldownMs   = 10000;
      uiDirty = true;
    } else if (!ntpSynced && (now - wifiStateStartMs >= 65000UL)) {
      startNistNtpSync();
    }
    return;
  }

  if (wifiState == WIFI_ST_COOLDOWN) {
    if (!wifiUiScanning && (now - wifiStateStartMs >= wifiCooldownMs)) {
      startAsyncWifiScan();
    }
  }
}

const char* wifiShortTag() {
  if (!wifiEnabled) return "OFF";
  if (wifiState == WIFI_ST_CONNECTED && WiFi.status() == WL_CONNECTED) return "OK";
  if (wifiState == WIFI_ST_SCANNING || wifiState == WIFI_ST_CONNECTING) return "..";
  return "--";
}

void formatWifiOptionLine(char* out, size_t len) {
  if (!wifiEnabled) {
    snprintf(out, len, "WiFi: TAT");
  } else if (wifiState == WIFI_ST_CONNECTED && WiFi.status() == WL_CONNECTED) {
    snprintf(out, len, "WiFi: OK (%.9s)", wifiTargetSsid.c_str());
  } else if (wifiState == WIFI_ST_SCANNING) {
    snprintf(out, len, "WiFi: BAT (Quet...)");
  } else if (wifiState == WIFI_ST_CONNECTING) {
    snprintf(out, len, "WiFi: Dang noi...");
  } else {
    snprintf(out, len, "WiFi: BAT (Cho mang)");
  }
}

// ===================== CẢM BIẾN & TRẠNG THÁI =====================
MAX30105 particleSensor;
Adafruit_MLX90614 mlx = Adafruit_MLX90614();

#define REPORTING_PERIOD_MS 1000
uint32_t tsLastReport = 0;

bool maxOK = false, mpuOK = false, mlxOK = false;
uint8_t mpuAddr = 0x68;
bool sosActive = false;
bool alertBuzzerEnabled = true;
bool alertMuted = false;
UiScreen screenBeforeSos = UI_SCR_CLOCK;

float latestTempC = NAN;
float batteryVoltage = 0.0f;
int   batteryPercent = 0;

const byte RATE_SIZE = 4;
byte rates[RATE_SIZE];
byte rateSpot = 0;
long lastBeat = 0;
float beatsPerMinute = 0;
int beatAvg = 0;
int spo2Val = 0;
bool fingerDetected = false;
unsigned long fingerSinceMs = 0;
uint32_t lastIrValue = 0;
uint32_t lastRedValue = 0;

int stepCount = 0;
String currentActivity = "Dung yen";
float accelMagnitude = 9.81f;
unsigned long lastAccelSample = 0;

// Trạng thái công khai dùng chung cho UI, Còi, BLE & Firebase
ActivityState activityState = ACT_IDLE;
bool          fallDetected  = false;

// ===================== ĐÁNH GIÁ NGƯỠNG =====================
Severity evalTemp(float t, const ProfileThresholds& p) {
  if (isnan(t)) return SEV_NORMAL;
  if (t <= p.tempLowAlert || t >= p.tempHighAlert) return SEV_DANGER;
  if (t <= p.tempLowWarn  || t >= p.tempHighWarn)  return SEV_CAUTION;
  return SEV_NORMAL;
}

Severity evalOverall(float tempC) {
  if (fallDetected) return SEV_DANGER;
  const ProfileThresholds& p = kProfiles[profileIdx];
  Severity s = evalTemp(tempC, p);
  if (fingerDetected && beatAvg > 0) {
    if (beatAvg < p.hrLowAlert || beatAvg > p.hrHighAlert) s = SEV_DANGER;
    else if ((beatAvg < p.hrLowWarn || beatAvg > p.hrHighWarn) && s < SEV_CAUTION) s = SEV_CAUTION;
  }
  if (fingerDetected && spo2Val > 0) {
    if (spo2Val < p.spo2Alert) s = SEV_DANGER;
    else if (spo2Val < p.spo2Warn && s < SEV_CAUTION) s = SEV_CAUTION;
  }
  return s;
}

// ===================== BỘ ĐỆM LỊCH SỬ XEM TRÊN ĐỒNG HỒ (2. HISTORY) =====================
const int kUiHistCap = 20;
UiHistoryItem uiHistBuf[kUiHistCap];
int uiHistWriteIdx = 0;
int uiHistCount    = 0;
int uiHistViewPos  = 0;
uint32_t lastUiHistSaveMs = 0;

void pushUiHistory(float tempC, bool forceNow = false) {
  bool abnormal = (evalOverall(tempC) == SEV_DANGER);
  bool ready    = fingerDetected && beatAvg > 0;
  if (!forceNow && !abnormal && !ready) return;

  uint32_t now = millis();
  uint32_t interval = abnormal ? 15000UL : 60000UL;
  if (!forceNow && lastUiHistSaveMs != 0 && (now - lastUiHistSaveMs) < interval) return;
  lastUiHistSaveMs = now;

  UiHistoryItem item;
  struct tm tmNow;
  if (getLocalTime(&tmNow, 5)) {
    snprintf(item.timeText, sizeof(item.timeText), "%02d:%02d  %02d/%02d",
             tmNow.tm_hour, tmNow.tm_min, tmNow.tm_mday, tmNow.tm_mon + 1);
  } else {
    snprintf(item.timeText, sizeof(item.timeText), "Uptime %lus", (unsigned long)(now / 1000UL));
  }
  item.bpm      = beatAvg;
  item.spo2     = spo2Val;
  item.tempC    = tempC;
  item.steps    = stepCount;
  item.activity = activityToText(activityState);

  uiHistBuf[uiHistWriteIdx] = item;
  uiHistWriteIdx = (uiHistWriteIdx + 1) % kUiHistCap;
  if (uiHistCount < kUiHistCap) uiHistCount++;
}

void refreshHistoryScreen() {
  if (uiHistCount <= 0) {
    watchUiUpdateHistory(0, 0, nullptr);
    return;
  }
  uiHistViewPos %= uiHistCount;
  int newestIdx = (uiHistWriteIdx - 1 + kUiHistCap) % kUiHistCap;
  int realIdx   = (newestIdx - uiHistViewPos + kUiHistCap) % kUiHistCap;
  watchUiUpdateHistory(uiHistViewPos, uiHistCount, &uiHistBuf[realIdx]);
}

// ===================== CALLBACKS BLE =====================
class ConfigCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* c) override {
    size_t len = c->getLength();
    if (len < 1) return;
    const uint8_t* data = c->getData();
    uint8_t val = data[0];
    if (val == 0x10) { // Lệnh reset số bước chân từ app
      remoteResetSteps = true;
      uint8_t cur = profileIdx;
      c->setValue(&cur, 1);
      Serial.println("[BLE] App yeu cau reset buoc chan");
      return;
    }
    if (val == 0x20 || val == 0x21 || val == 0x22) { // Đồng bộ tên chủ + danh sách khách SOS theo từng mảnh
      if (val == 0x20) sosBleRxLen = 0;
      for (size_t i = 1; i < len && sosBleRxLen < sizeof(sosBleRxBuf) - 1; i++) {
        sosBleRxBuf[sosBleRxLen++] = (char)data[i];
      }
      sosBleRxBuf[sosBleRxLen] = '\0';
      if (val == 0x22) {
        portENTER_CRITICAL(&sosInfoMux);
        strncpy(sosPendingBuf, sosBleRxBuf, sizeof(sosPendingBuf) - 1);
        sosPendingBuf[sizeof(sosPendingBuf) - 1] = '\0';
        sosInfoPending = true;
        portEXIT_CRITICAL(&sosInfoMux);
      }
      uint8_t cur = profileIdx;
      c->setValue(&cur, 1);
      return;
    }
    uint8_t idx = (val <= 2) ? val : 0;
    profileIdx = idx;
    c->setValue(&idx, 1);
    prefs.putUChar("profile", idx);
    uiDirty = true;
    Serial.printf("[BLE] Doi tuong -> %s\n", kProfiles[idx].label);
  }
};

class SyncCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* c) override {
    if (c->getLength() >= 1 && c->getData()[0] == 0x01) {
      syncRequested = true;
    }
  }
};

class ServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer* s) override {
    deviceConnected = true;
    uiDirty = true;
    Serial.println("[BLE] Thiet bi da ket noi");
  }
  void onDisconnect(BLEServer* s) override {
    deviceConnected = false;
    syncRequested = false;
    uiDirty = true;
    Serial.println("[BLE] Mat ket noi, phat lai quang cao...");
    BLEDevice::startAdvertising();
  }
};

// ===================== ĐỒNG HỒ DỰ PHÒNG TRƯỚC KHI ĐỒNG BỘ NIST =====================
void initClockFromBuildTime() {
  setenv("TZ", kTzVietnam, 1);
  tzset();

  char monStr[4] = {};
  int day = 23, year = 2026, hour = 15, minute = 0, sec = 0;
  sscanf(__DATE__, "%3s %d %d", monStr, &day, &year);
  sscanf(__TIME__, "%d:%d:%d", &hour, &minute, &sec);

  const char* months[12] = {
    "Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"
  };
  int mon = 12;
  for (int i = 0; i < 12; i++) {
    if (strncmp(monStr, months[i], 3) == 0) { mon = i + 1; break; }
  }

  struct tm t = {};
  t.tm_year = year - 1900;
  t.tm_mon  = mon - 1;
  t.tm_mday = day;
  t.tm_hour = hour;
  t.tm_min  = minute;
  t.tm_sec  = sec;
  struct timeval tv = { .tv_sec = mktime(&t), .tv_usec = 0 };
  settimeofday(&tv, nullptr);
}

// ===================== CÒI & PIN =====================
void beepShort(uint16_t freq = 2600, uint16_t durMs = 35) {
  tone(PIN_BZ1, freq, durMs);
}

// Bảng đường cong xả phi tuyến cố định 11 mốc cho pin Li-Po 1S (3.30V = 0% .. 4.20V = 100%)
static const float kLipoLutV[11] = {
  3.30f, 3.69f, 3.73f, 3.77f, 3.80f, 3.84f,
  3.87f, 3.95f, 4.02f, 4.11f, 4.20f
};
static const uint8_t kLipoLutPct[11] = {
    0,    10,    20,    30,    40,    50,
   60,    70,    80,    90,   100
};

int lipoVoltageToPercent(float v) {
  if (v <= kLipoLutV[0])  return 0;
  if (v >= kLipoLutV[10]) return 100;
  for (int i = 0; i < 10; i++) {
    if (v <= kLipoLutV[i + 1]) {
      float frac = (v - kLipoLutV[i]) / (kLipoLutV[i + 1] - kLipoLutV[i]);
      return constrain((int)lroundf(kLipoLutPct[i] + frac * (kLipoLutPct[i + 1] - kLipoLutPct[i])), 0, 100);
    }
  }
  return 100;
}

// Đọc 16 mẫu ADC trên IO4, bỏ 4 mẫu thấp nhất + 4 mẫu cao nhất để triệt xung Wi-Fi/BLE/SPI
void updateBattery() {
  const int N = 16;
  uint32_t s[N];
  for (int i = 0; i < N; i++) {
    s[i] = analogReadMilliVolts(PIN_T_VOLT);
    delayMicroseconds(50);
  }
  for (int i = 1; i < N; i++) {
    uint32_t key = s[i];
    int j = i - 1;
    while (j >= 0 && s[j] > key) {
      s[j + 1] = s[j];
      j--;
    }
    s[j + 1] = key;
  }
  uint32_t sum = 0;
  for (int i = 4; i < N - 4; i++) sum += s[i];
  float v = ((sum / 8.0f) * 2.0f) / 1000.0f;

  bool firstRead = (batteryVoltage < 0.5f);
  batteryVoltage = firstRead ? v : (0.85f * batteryVoltage + 0.15f * v);

  int rawPct = lipoVoltageToPercent(batteryVoltage);
  static unsigned long lastPctChangeMs = 0;
  unsigned long now = millis();

  // Chống nhấp nháy ±1% quanh ngưỡng chuyển bậc
  if (firstRead) {
    batteryPercent = rawPct;
    lastPctChangeMs = now;
  } else if (rawPct != batteryPercent) {
    int diff = abs(rawPct - batteryPercent);
    if (diff >= 2 || (now - lastPctChangeMs >= 5000UL)) {
      batteryPercent += (rawPct > batteryPercent) ? 1 : -1;
      lastPctChangeMs = now;
    }
  }
}

void updateBuzzerAlarm(Severity sev) {
  static unsigned long lastBuzzMs = 0;
  unsigned long now = millis();

  if (sosActive) {
    if (now - lastBuzzMs >= 350) {
      lastBuzzMs = now;
      static bool hi = false;
      hi = !hi;
      tone(PIN_BZ1, hi ? 3100 : 2200, 220);
    }
    return;
  }

  if (sev == SEV_DANGER && alertBuzzerEnabled && !alertMuted) {
    if (now - lastBuzzMs >= 2000) {
      lastBuzzMs = now;
      tone(PIN_BZ1, 2731, 140);
    }
  } else if (sev != SEV_DANGER) {
    alertMuted = false;
  }
}

// ===================== PHÂN LOẠI 5 TRẠNG THÁI & TÉ NGÃ (MPU6050 50Hz) =====================
// Cấu hình cửa sổ trượt 1 giây (50 mẫu @ 50Hz)
static const int IMU_WIN = 50;
float winAMag[IMU_WIN];
float winGMag[IMU_WIN];
float histGx[IMU_WIN], histGy[IMU_WIN], histGz[IMU_WIN]; // Bộ đệm vector trọng lực 1s trước
int   winIdx   = 0;
int   winCount = 0;

// Vector trọng lực lọc thông thấp hiện tại
float gravX = 0.0f, gravY = 0.0f, gravZ = 1.0f;

// Biến đếm bước chân & tính Cadence (bước/phút)
float         stepSmoothA   = 1.0f;
bool          stepArmed     = true;
unsigned long lastStepMs    = 0;
unsigned long stepIntBuf[4] = { 0, 0, 0, 0 };
int           stepIntIdx    = 0;
int           stepIntCount  = 0;
float         currentSpm    = 0.0f;

// Biến máy trạng thái té ngã
FallFsmState  fallFsm         = FALL_IDLE;
unsigned long fallStateMs     = 0;
uint8_t       freefallTicks   = 0;
bool          fallHadFreefall = false;
float         preFallGx = 0.0f, preFallGy = 0.0f, preFallGz = 1.0f;
uint8_t       postMoveTicks   = 0;

bool initMPU6050() {
  const uint8_t addrs[2] = { 0x68, 0x69 };
  for (int i = 0; i < 2; i++) {
    Wire.beginTransmission(addrs[i]);
    if (Wire.endTransmission() == 0) {
      mpuAddr = addrs[i];
      Wire.beginTransmission(mpuAddr); Wire.write(0x6B); Wire.write(0x00); // Wake up
      if (Wire.endTransmission() != 0) continue;
      delay(20);
      Wire.beginTransmission(mpuAddr); Wire.write(0x1A); Wire.write(0x04); Wire.endTransmission(); // DLPF 21Hz
      Wire.beginTransmission(mpuAddr); Wire.write(0x1B); Wire.write(0x10); Wire.endTransmission(); // Gyro ±1000 dps
      Wire.beginTransmission(mpuAddr); Wire.write(0x1C); Wire.write(0x10); Wire.endTransmission(); // Accel ±8g
      return true;
    }
  }
  return false;
}

bool readMPU6050Full(ImuSample &out) {
  Wire.beginTransmission(mpuAddr);
  Wire.write(0x3B);
  if (Wire.endTransmission(false) != 0) return false;
  if (Wire.requestFrom((int)mpuAddr, 14, true) != 14) return false;

  int16_t rawAx = (Wire.read() << 8) | Wire.read();
  int16_t rawAy = (Wire.read() << 8) | Wire.read();
  int16_t rawAz = (Wire.read() << 8) | Wire.read();
  (void)Wire.read(); (void)Wire.read(); // Bỏ qua nhiệt độ chip MPU6050
  int16_t rawGx = (Wire.read() << 8) | Wire.read();
  int16_t rawGy = (Wire.read() << 8) | Wire.read();
  int16_t rawGz = (Wire.read() << 8) | Wire.read();

  out.ax   = rawAx / 4096.0f; // ±8g -> 4096 LSB/g
  out.ay   = rawAy / 4096.0f;
  out.az   = rawAz / 4096.0f;
  out.gx   = rawGx / 32.8f;   // ±1000 dps -> 32.8 LSB/(deg/s)
  out.gy   = rawGy / 32.8f;
  out.gz   = rawGz / 32.8f;
  out.aMag = sqrtf(out.ax * out.ax + out.ay * out.ay + out.az * out.az);
  out.gMag = sqrtf(out.gx * out.gx + out.gy * out.gy + out.gz * out.gz);
  return !isnan(out.aMag) && !isnan(out.gMag) && out.aMag < 12.0f;
}

float calcTiltAngleDeg(float x1, float y1, float z1, float x2, float y2, float z2) {
  float n1 = sqrtf(x1 * x1 + y1 * y1 + z1 * z1);
  float n2 = sqrtf(x2 * x2 + y2 * y2 + z2 * z2);
  if (n1 < 0.2f || n2 < 0.2f) return 0.0f;
  float cosA = constrain((x1 * x2 + y1 * y2 + z1 * z2) / (n1 * n2), -1.0f, 1.0f);
  return acosf(cosA) * 57.29578f;
}

const char* activityToText(ActivityState st) {
  switch (st) {
    case ACT_WALK:   return "Di bo";
    case ACT_JOG:    return "Chay bo";
    case ACT_SPRINT: return "Chay nhanh";
    case ACT_FALL:   return "Te nga!";
    default:         return "Dung yen";
  }
}

void queueFirebaseIfNeeded(float tempC, bool forceNow = false);

void clearFallAlert() {
  bool wasFall = fallDetected || (activityState == ACT_FALL);
  fallDetected = false;
  fallFsm      = FALL_IDLE;
  if (activityState == ACT_FALL) {
    activityState   = ACT_IDLE;
    currentActivity = activityToText(activityState);
  }
  uiDirty = true;
  if (wasFall) queueFirebaseIfNeeded(latestTempC, true);
}

// Gọi trong loop() mỗi 20ms (50Hz)
void processMPU6050Sample(const ImuSample &s) {
  unsigned long now = millis();

  // 1. Cập nhật bộ đệm vòng 1 giây & vector trọng lực nền
  gravX = 0.90f * gravX + 0.10f * s.ax;
  gravY = 0.90f * gravY + 0.10f * s.ay;
  gravZ = 0.90f * gravZ + 0.10f * s.az;

  int oldestIdx = (winCount == IMU_WIN) ? winIdx : 0;

  winAMag[winIdx] = s.aMag;
  winGMag[winIdx] = s.gMag;
  histGx[winIdx]  = gravX;
  histGy[winIdx]  = gravY;
  histGz[winIdx]  = gravZ;
  winIdx = (winIdx + 1) % IMU_WIN;
  if (winCount < IMU_WIN) winCount++;

  // 2. Đếm bước chân & tính nhịp bước SPM (hỗ trợ cả chạy nhanh tới ~270 SPM)
  stepSmoothA = 0.65f * stepSmoothA + 0.35f * s.aMag;
  float dynPeak = stepSmoothA - 1.0f;

  if (dynPeak < 0.08f) stepArmed = true;
  if (stepArmed && dynPeak > 0.18f && (now - lastStepMs) >= 210UL) {
    unsigned long dt = now - lastStepMs;
    lastStepMs = now;
    stepArmed  = false;
    stepCount++;

    if (dt >= 210UL && dt <= 1300UL) {
      stepIntBuf[stepIntIdx] = dt;
      stepIntIdx = (stepIntIdx + 1) % 4;
      if (stepIntCount < 4) stepIntCount++;
      unsigned long sumDt = 0;
      for (int i = 0; i < stepIntCount; i++) sumDt += stepIntBuf[i];
      currentSpm = 60000.0f / ((float)sumDt / (float)stepIntCount);
    }
  }
  if (now - lastStepMs > 2200UL) {
    currentSpm   = 0.0f;
    stepIntCount = 0;
  }

  // 3. Máy trạng thái phát hiện Té ngã (4 pha)
  switch (fallFsm) {
    case FALL_IDLE:
      if (s.aMag < 0.55f) {
        if (++freefallTicks >= 2) { // Rơi tự do >= 40ms
          fallFsm         = FALL_FREEFALL;
          fallStateMs     = now;
          fallHadFreefall = true;
          preFallGx       = histGx[oldestIdx];
          preFallGy       = histGy[oldestIdx];
          preFallGz       = histGz[oldestIdx];
        }
      } else {
        freefallTicks = 0;
        if (s.aMag > 3.20f && s.gMag > 220.0f) { // Va chạm cực mạnh trực tiếp
          fallFsm         = FALL_POST_WAIT;
          fallStateMs     = now;
          fallHadFreefall = false;
          preFallGx       = histGx[oldestIdx];
          preFallGy       = histGy[oldestIdx];
          preFallGz       = histGz[oldestIdx];
          postMoveTicks   = 0;
        }
      }
      break;

    case FALL_FREEFALL:
      if (s.aMag > 2.40f && s.gMag > 150.0f) {
        fallFsm       = FALL_POST_WAIT;
        fallStateMs   = now;
        postMoveTicks = 0;
      } else if (now - fallStateMs > 650UL) {
        fallFsm       = FALL_IDLE;
        freefallTicks = 0;
      }
      break;

    case FALL_POST_WAIT:
      if (now - fallStateMs >= 800UL) { // Bỏ qua 0.8s rung nảy sau va chạm
        fallFsm       = FALL_CONFIRM;
        fallStateMs   = now;
        postMoveTicks = 0;
      }
      break;

    case FALL_CONFIRM:
      if (fabsf(s.aMag - 1.0f) > 0.35f || s.gMag > 90.0f) {
        if (++postMoveTicks >= 8) { // Vẫn đang chạy / cử động -> hủy báo ngã giả
          fallFsm       = FALL_IDLE;
          freefallTicks = 0;
          break;
        }
      } else if (postMoveTicks > 0) {
        postMoveTicks--;
      }

      if (now - fallStateMs >= 2000UL) { // Bất động đủ 2.0 giây
        float tiltDeg = calcTiltAngleDeg(preFallGx, preFallGy, preFallGz, gravX, gravY, gravZ);
        if (fallHadFreefall || tiltDeg > 45.0f) {
          fallFsm         = FALL_TRIGGERED;
          fallDetected    = true;
          alertMuted      = false;
          activityState   = ACT_FALL;
          currentActivity = activityToText(ACT_FALL);
          uiDirty         = true;
          queueFirebaseIfNeeded(latestTempC, true);
          if (Serial && Serial.availableForWrite() >= 64) {
            Serial.printf("[MPU6050] CANH BAO TE NGA! (Freefall=%d, Tilt=%.1f deg)\n",
                          fallHadFreefall ? 1 : 0, tiltDeg);
          }
        } else {
          fallFsm = FALL_IDLE;
        }
        freefallTicks = 0;
      }
      break;

    case FALL_TRIGGERED:
      return;
  }

  // 4. Phân loại 4 trạng thái vận động mỗi 200ms (cửa sổ 1 giây + hysteresis 0.6s)
  static unsigned long lastClassifyMs = 0;
  static ActivityState candState      = ACT_IDLE;
  static uint8_t       candStableCnt  = 0;

  if (winCount < 25 || (now - lastClassifyMs < 200UL)) return;
  lastClassifyMs = now;

  float meanA = 0.0f;
  for (int i = 0; i < winCount; i++) meanA += winAMag[i];
  meanA /= (float)winCount;

  float varA = 0.0f, sumG2 = 0.0f;
  for (int i = 0; i < winCount; i++) {
    float da = winAMag[i] - meanA;
    varA  += da * da;
    sumG2 += winGMag[i] * winGMag[i];
  }
  float stdA = sqrtf(varA / (float)winCount);
  float rmsG = sqrtf(sumG2 / (float)winCount);

  ActivityState nextState = ACT_IDLE;
  bool hasSteps = (now - lastStepMs <= 2200UL);

  if (!hasSteps && stdA < 0.09f) {
    nextState = ACT_IDLE;
  } else if (stdA >= 0.85f && (currentSpm >= 170.0f || rmsG >= 260.0f)) {
    nextState = ACT_SPRINT;
  } else if (stdA >= 0.35f && (currentSpm >= 125.0f || rmsG >= 120.0f)) {
    nextState = ACT_JOG;
  } else if (hasSteps || stdA >= 0.10f) {
    nextState = ACT_WALK;
  } else {
    nextState = ACT_IDLE;
  }

  if (nextState == candState) {
    if (candStableCnt < 3) candStableCnt++;
    if (candStableCnt >= 3 && activityState != candState) {
      activityState   = candState;
      currentActivity = activityToText(activityState);
      uiDirty         = true;
    }
  } else {
    candState     = nextState;
    candStableCnt = 1;
  }
}

void scanI2CDevices() {
  Serial.println("\n--- QUET BUS I2C (SDA=IO8, SCL=IO9, 100kHz) ---");
  int count = 0;
  for (byte address = 1; address < 127; address++) {
    Wire.beginTransmission(address);
    if (Wire.endTransmission() == 0) {
      Serial.printf(" -> Tim thay: 0x%02X", address);
      if (address == 0x57) Serial.print(" (MAX30102)");
      else if (address == 0x5A) Serial.print(" (MLX90614)");
      else if (address == 0x68 || address == 0x69) Serial.print(" (MPU6050)");
      Serial.println();
      count++;
    }
  }
  Serial.printf("=> Tong cong tim thay %d/3 cam bien I2C.\n\n", count);
}

// ===================== MAX30102 (FIFO KHÔNG CHẶN) =====================
void updateMAX30102() {
  if (!maxOK) return;
  particleSensor.check();

  while (particleSensor.available()) {
    lastRedValue = particleSensor.getFIFORed();
    lastIrValue  = particleSensor.getFIFOIR();
    particleSensor.nextSample();

    if (lastIrValue < 50000) {
      fingerDetected = false;
      fingerSinceMs = 0;
      beatAvg = 0;
      spo2Val = 0;
      continue;
    }

    if (!fingerDetected) fingerSinceMs = millis();
    fingerDetected = true;

    if (checkForBeat(lastIrValue) == true) {
      long delta = millis() - lastBeat;
      lastBeat = millis();
      beatsPerMinute = 60.0f / (delta / 1000.0f);

      if (beatsPerMinute < 255 && beatsPerMinute > 20) {
        rates[rateSpot++] = (byte)beatsPerMinute;
        rateSpot %= RATE_SIZE;
        beatAvg = 0;
        for (byte x = 0; x < RATE_SIZE; x++) beatAvg += rates[x];
        beatAvg /= RATE_SIZE;
      }
    }

    if (beatAvg > 45 && lastIrValue > 0) {
      float ratio = (float)lastRedValue / (float)lastIrValue;
      int calcSpO2 = (int)(110.0f - 18.0f * ratio);
      if (calcSpO2 > 100) calcSpO2 = 99;
      if (calcSpO2 < 80)  calcSpO2 = 96;
      spo2Val = calcSpO2;
    }
  }
}

// ===================== MLX90614 =====================
bool beginMLX() {
  for (int i = 0; i < 3; i++) {
    if (mlx.begin(0x5A, &Wire)) {
      Wire.setClock(100000);
      return true;
    }
    delay(100);
  }
  return false;
}

float readMLX() {
  if (!mlxOK) return NAN;
  float t = mlx.readObjectTempC();
  if (isnan(t) || t < -70.0f || t > 380.0f) return NAN;
  return t;
}

uint8_t activityCode() {
  return (uint8_t)activityState;
}

// ===================== BLE =====================
void setupBLE() {
  BLEDevice::init("ESP32_HealthBand");
  pServer = BLEDevice::createServer();
  pServer->setCallbacks(new ServerCallbacks());

  BLEService* hrService = pServer->createService(HR_SERVICE_UUID);
  hrChar = hrService->createCharacteristic(
    HR_MEASUREMENT_UUID,
    BLECharacteristic::PROPERTY_NOTIFY
  );
  hrChar->addDescriptor(new BLE2902());
  hrService->start();

  BLEService* healthService = pServer->createService(HEALTH_SERVICE_UUID);
  healthChar = healthService->createCharacteristic(
    HEALTH_DATA_UUID,
    BLECharacteristic::PROPERTY_NOTIFY | BLECharacteristic::PROPERTY_READ
  );
  healthChar->addDescriptor(new BLE2902());

  configChar = healthService->createCharacteristic(
    HEALTH_CONFIG_UUID,
    BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_READ | BLECharacteristic::PROPERTY_NOTIFY
  );
  configChar->addDescriptor(new BLE2902());
  configChar->setCallbacks(new ConfigCallbacks());
  uint8_t curProf = profileIdx;
  configChar->setValue(&curProf, 1);

  syncChar = healthService->createCharacteristic(
    HEALTH_SYNC_UUID,
    BLECharacteristic::PROPERTY_NOTIFY | BLECharacteristic::PROPERTY_WRITE
  );
  syncChar->addDescriptor(new BLE2902());
  syncChar->setCallbacks(new SyncCallbacks());

  healthService->start();

  BLEAdvertising* adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(HR_SERVICE_UUID);
  adv->setScanResponse(true);
  adv->setMinPreferred(0x06);
  BLEDevice::startAdvertising();

  Serial.println("[BLE] Dang phat quang cao: ESP32_HealthBand");
}

void sendBLE(float tempC) {
  if (!deviceConnected) return;

  uint8_t hr[2] = { 0x00, (uint8_t)beatAvg };
  hrChar->setValue(hr, 2);
  hrChar->notify();

  uint8_t pkt[9];
  int16_t t10 = isnan(tempC) ? (int16_t)0x7FFF : (int16_t)lroundf(tempC * 10.0f);
  uint32_t steps = (uint32_t)stepCount;

  pkt[0] = (uint8_t)spo2Val;
  pkt[1] = t10 & 0xFF;
  pkt[2] = (t10 >> 8) & 0xFF;
  pkt[3] = steps & 0xFF;
  pkt[4] = (steps >> 8) & 0xFF;
  pkt[5] = (steps >> 16) & 0xFF;
  pkt[6] = (steps >> 24) & 0xFF;
  pkt[7] = activityCode();
  pkt[8] = (fingerDetected ? 0x01 : 0) | (maxOK ? 0x02 : 0) |
           (mpuOK ? 0x04 : 0) | (mlxOK ? 0x08 : 0) | (sosActive ? 0x10 : 0);

  healthChar->setValue(pkt, sizeof(pkt));
  healthChar->notify();
}

// ===================== BỘ ĐỆM OFFLINE ĐỒNG BỘ BLE =====================
struct OfflineRecord {
  uint8_t  bpm;
  uint8_t  spo2;
  int16_t  temp10;
  uint32_t steps;
  uint8_t  activity;
  uint8_t  flags;
  uint32_t recordedMs;
};

const int kOfflineCap = 200;
OfflineRecord offlineBuf[kOfflineCap];
int offlineHead = 0;
int offlineCount = 0;
uint32_t lastOfflineSaveMs = 0;
uint32_t lastSyncFlushMs = 0;

void recordOfflineIfNeeded(float tempC) {
  const ProfileThresholds& prof = kProfiles[profileIdx];
  bool abnormal = sosActive || (evalOverall(tempC) == SEV_DANGER) ||
                  (!isnan(tempC) && tempC <= prof.tempLowWarn);
  bool normalReady = fingerDetected && beatAvg > 0;
  if (!abnormal && !normalReady) return;

  uint32_t now = millis();
  uint32_t interval = abnormal ? 15000UL : 300000UL;
  if (lastOfflineSaveMs != 0 && (now - lastOfflineSaveMs) < interval) return;
  lastOfflineSaveMs = now;

  OfflineRecord r;
  r.bpm        = (uint8_t)constrain(beatAvg, 0, 255);
  r.spo2       = (uint8_t)constrain(spo2Val, 0, 100);
  r.temp10     = isnan(tempC) ? (int16_t)0x7FFF : (int16_t)lroundf(tempC * 10.0f);
  r.steps      = (uint32_t)stepCount;
  r.activity   = activityCode();
  r.flags      = (fingerDetected ? 0x01 : 0x00) | (sosActive ? 0x10 : 0x00);
  r.recordedMs = now;

  if (offlineCount == kOfflineCap) {
    offlineBuf[offlineHead] = r;
    offlineHead = (offlineHead + 1) % kOfflineCap;
  } else {
    int idx = (offlineHead + offlineCount) % kOfflineCap;
    offlineBuf[idx] = r;
    offlineCount++;
  }
}

void flushNextOfflineRecord() {
  if (!deviceConnected || !syncRequested) return;
  if (offlineCount == 0) {
    syncRequested = false;
    return;
  }
  uint32_t now = millis();
  if (now - lastSyncFlushMs < 30) return;
  lastSyncFlushMs = now;

  OfflineRecord r = offlineBuf[offlineHead];
  offlineHead = (offlineHead + 1) % kOfflineCap;
  offlineCount--;

  uint32_t ageSec = (now - r.recordedMs) / 1000UL;
  uint8_t pkt[14];
  pkt[0]  = r.bpm;
  pkt[1]  = r.spo2;
  pkt[2]  = r.temp10 & 0xFF;
  pkt[3]  = (r.temp10 >> 8) & 0xFF;
  pkt[4]  = r.steps & 0xFF;
  pkt[5]  = (r.steps >> 8) & 0xFF;
  pkt[6]  = (r.steps >> 16) & 0xFF;
  pkt[7]  = (r.steps >> 24) & 0xFF;
  pkt[8]  = r.activity;
  pkt[9]  = r.flags;
  pkt[10] = ageSec & 0xFF;
  pkt[11] = (ageSec >> 8) & 0xFF;
  pkt[12] = (ageSec >> 16) & 0xFF;
  pkt[13] = (ageSec >> 24) & 0xFF;

  syncChar->setValue(pkt, sizeof(pkt));
  syncChar->notify();
}

// ===================== ĐẨY DỮ LIỆU LÊN FIREBASE QUA WI-FI (KHI KHÔNG CÓ BLE) =====================
static const char* kFirebaseUrl  = "https://realtime-b0825-default-rtdb.asia-southeast1.firebasedatabase.app";
static const char* kFirebaseRoom = "gia-dinh-1";  // Khớp _roomCode mặc định trong app Flutter
const char* kProfileIds[3]       = { "adult", "athlete", "elder" };

portMUX_TYPE     fbMux             = portMUX_INITIALIZER_UNLOCKED;
FirebaseSnapshot fbSnap            = {};
bool             fbHasLive         = false;
bool             fbHasHistory      = false;
volatile bool    fbOnline          = false;
volatile bool    fbProfilePush     = false;
volatile int8_t  fbRemoteProfile   = -1;
uint32_t         lastFbLiveQueueMs = 0;
uint32_t         lastFbHistQueueMs = 0;
bool             lastFbSosSent     = false;
bool             lastFbFallSent    = false;

Severity evalAlertSeverity(const FirebaseSnapshot& s) {
  if (s.sos || s.fall) return SEV_DANGER;
  const ProfileThresholds& p = kProfiles[s.profileIdx <= 2 ? s.profileIdx : 0];
  Severity sev = evalTemp(s.tempC, p);
  if (s.fingerOn && s.warmedUp && s.bpm > 0) {
    if (s.bpm < p.hrLowAlert || s.bpm > p.hrHighAlert) sev = SEV_DANGER;
    else if ((s.bpm < p.hrLowWarn || s.bpm > p.hrHighWarn) && sev < SEV_CAUTION) sev = SEV_CAUTION;
  }
  if (s.fingerOn && s.warmedUp && s.spo2 > 0) {
    if (s.spo2 < p.spo2Alert) sev = SEV_DANGER;
    else if (s.spo2 < p.spo2Warn && sev < SEV_CAUTION) sev = SEV_CAUTION;
  }
  return sev;
}

void buildFirebaseJson(const FirebaseSnapshot& s, char* out, size_t outSize) {
  const ProfileThresholds& p = kProfiles[s.profileIdx <= 2 ? s.profileIdx : 0];
  Severity sev = evalAlertSeverity(s);

  char alerts[220];
  size_t pos = 0;
  alerts[pos++] = '[';
  auto addAlert = [&](const char* msg) {
    if (pos >= sizeof(alerts) - 4) return;
    int n = snprintf(alerts + pos, sizeof(alerts) - pos, "%s\"%s\"", (pos > 1) ? "," : "", msg);
    if (n > 0 && pos + (size_t)n < sizeof(alerts) - 2) pos += (size_t)n;
  };

  if (s.sos)  addAlert("SOS khan cap");
  if (s.fall) addAlert("Phat hien te nga!");
  if (s.fingerOn && s.warmedUp && s.bpm > 0) {
    if (s.bpm > p.hrHighWarn) {
      char buf[40]; snprintf(buf, sizeof(buf), "Nhip tim cao (%d bpm)", s.bpm); addAlert(buf);
    } else if (s.bpm < p.hrLowWarn) {
      char buf[40]; snprintf(buf, sizeof(buf), "Nhip tim thap (%d bpm)", s.bpm); addAlert(buf);
    }
  }
  if (s.fingerOn && s.warmedUp && s.spo2 > 0 && s.spo2 < p.spo2Warn) {
    char buf[32]; snprintf(buf, sizeof(buf), "SpO2 thap (%d%%)", s.spo2); addAlert(buf);
  }
  if (!isnan(s.tempC)) {
    if (s.tempC <= p.tempLowWarn) {
      char buf[40]; snprintf(buf, sizeof(buf), "Nhiet do thap (%.1f C)", s.tempC); addAlert(buf);
    } else if (s.tempC >= p.tempHighWarn) {
      char buf[40]; snprintf(buf, sizeof(buf), "Nhiet do cao (%.1f C)", s.tempC); addAlert(buf);
    }
  }
  alerts[pos++] = ']';
  alerts[pos]   = '\0';

  char tempStr[16];
  if (isnan(s.tempC)) strcpy(tempStr, "null");
  else                snprintf(tempStr, sizeof(tempStr), "%.1f", s.tempC);

  const char* actText = activityToText((ActivityState)s.activity);
  const char* profId  = kProfileIds[s.profileIdx <= 2 ? s.profileIdx : 0];

  snprintf(out, outSize,
           "{\"bpm\":%d,\"spo2\":%d,\"tempC\":%s,\"steps\":%d,\"activity\":%u,"
           "\"activityText\":\"%s\",\"fingerOn\":%s,\"warmedUp\":%s,"
           "\"profileId\":\"%s\",\"severity\":%u,\"sos\":%s,\"fall\":%s,\"alerts\":%s,\"updatedAt\":%lld}",
           s.bpm, s.spo2, tempStr, s.steps, (unsigned)s.activity, actText,
           s.fingerOn ? "true" : "false", s.warmedUp ? "true" : "false",
           profId, (unsigned)sev, s.sos ? "true" : "false", s.fall ? "true" : "false",
           alerts, (long long)s.updatedAtMs);
}

void queueFirebaseIfNeeded(float tempC, bool forceNow) {
  bool wifiReady = wifiEnabled && (wifiState == WIFI_ST_CONNECTED) && (WiFi.status() == WL_CONNECTED);
  if (deviceConnected || !wifiReady) return;

  uint32_t now = millis();
  bool warmedUp = fingerDetected && (fingerSinceMs != 0) && (now - fingerSinceMs >= 10000UL);

  FirebaseSnapshot s;
  s.bpm        = beatAvg;
  s.spo2       = spo2Val;
  s.tempC      = tempC;
  s.steps      = stepCount;
  s.activity   = activityCode();
  s.fingerOn   = fingerDetected;
  s.warmedUp   = warmedUp;
  s.profileIdx = profileIdx;
  s.sos        = sosActive;
  s.fall       = fallDetected;

  struct timeval tv;
  gettimeofday(&tv, nullptr);
  s.updatedAtMs = (int64_t)tv.tv_sec * 1000LL + (int64_t)(tv.tv_usec / 1000);

  Severity sev = evalAlertSeverity(s);
  const ProfileThresholds& prof = kProfiles[s.profileIdx <= 2 ? s.profileIdx : 0];
  bool abnormal    = (sev == SEV_DANGER) || (!isnan(tempC) && tempC <= prof.tempLowWarn);
  bool normalReady = fingerDetected && warmedUp && beatAvg > 0;
  bool sosChanged  = (sosActive != lastFbSosSent);
  bool fallChanged = (fallDetected != lastFbFallSent);

  uint32_t liveInterval = (sev == SEV_DANGER) ? 1500UL : 3000UL;
  uint32_t histInterval = abnormal ? 15000UL : 300000UL;

  bool wantLive = forceNow || sosChanged || fallChanged || lastFbLiveQueueMs == 0 || (now - lastFbLiveQueueMs >= liveInterval);
  bool wantHist = (abnormal || normalReady) &&
                  (forceNow || (sosActive && sosChanged) || (fallDetected && fallChanged) ||
                   lastFbHistQueueMs == 0 || (now - lastFbHistQueueMs >= histInterval));
  if (!wantLive && !wantHist) return;

  portENTER_CRITICAL(&fbMux);
  fbSnap = s;
  if (wantLive) { fbHasLive = true; lastFbLiveQueueMs = now; }
  if (wantHist) { fbHasHistory = true; lastFbHistQueueMs = now; }
  lastFbSosSent  = sosActive;
  lastFbFallSent = fallDetected;
  portEXIT_CRITICAL(&fbMux);
}

void resetStepCount() {
  stepCount    = 0;
  currentSpm   = 0.0f;
  stepIntCount = 0;
  uiDirty      = true;
  if (deviceConnected) sendBLE(latestTempC);
  else                 queueFirebaseIfNeeded(latestTempC, true);
}

void applySosInfoRaw(const String& raw, bool saveToFlash) {
  sosInfoRaw = raw;
  if (saveToFlash) prefs.putString("sos_info", sosInfoRaw);

  UiSosInfo info = {};
  int start = 0;
  int lineIdx = 0;
  while (start <= (int)raw.length()) {
    int nl = raw.indexOf('\n', start);
    String line = (nl < 0) ? raw.substring(start) : raw.substring(start, nl);
    line.trim();
    if (lineIdx == 0) {
      strncpy(info.ownerName, line.c_str(), sizeof(info.ownerName) - 1);
      info.ownerName[sizeof(info.ownerName) - 1] = '\0';
    } else if (line.length() > 0 && info.contactCount < kSosMaxContacts) {
      int sep = line.indexOf('|');
      String cname  = (sep >= 0) ? line.substring(0, sep) : line;
      String cphone = (sep >= 0) ? line.substring(sep + 1) : "";
      cname.trim();
      cphone.trim();
      if (cname.length() > 0 || cphone.length() > 0) {
        UiSosContact& c = info.contacts[info.contactCount++];
        strncpy(c.name,  cname.length() > 0 ? cname.c_str() : "Khach", sizeof(c.name) - 1);
        c.name[sizeof(c.name) - 1] = '\0';
        strncpy(c.phone, cphone.c_str(), sizeof(c.phone) - 1);
        c.phone[sizeof(c.phone) - 1] = '\0';
      }
    }
    lineIdx++;
    if (nl < 0) break;
    start = nl + 1;
  }
  watchUiUpdateSos(info);
}

void firebaseUploadTask(void* param) {
  (void)param;
  WiFiClientSecure client;
  client.setInsecure();  // shortcut: bo qua verify CA cert, doi sang setCACert() neu can bao mat TLS chat
  HTTPClient http;
  http.setReuse(true);
  http.setTimeout(5000);

  char urlLive[160];
  char urlHist[160];
  char urlCfgRoot[160];
  char urlCfgProf[160];
  char json[512];
  snprintf(urlLive,    sizeof(urlLive),    "%s/devices/%s.json", kFirebaseUrl, kFirebaseRoom);
  snprintf(urlHist,    sizeof(urlHist),    "%s/history/%s.json", kFirebaseUrl, kFirebaseRoom);
  snprintf(urlCfgRoot, sizeof(urlCfgRoot), "%s/config/%s.json",  kFirebaseUrl, kFirebaseRoom);
  snprintf(urlCfgProf, sizeof(urlCfgProf), "%s/config/%s/profileId.json", kFirebaseUrl, kFirebaseRoom);

  unsigned long lastCfgPollMs = 0;
  int8_t  lastFbConfigProf = -1;
  int64_t lastFbResetAt    = 0;
  bool    fbResetSynced    = false;
  String  lastFbSosInfo    = "";

  for (;;) {
    bool wifiReady = wifiEnabled && (wifiState == WIFI_ST_CONNECTED) && (WiFi.status() == WL_CONNECTED);
    if (deviceConnected || !wifiReady) {
      fbOnline = false;
      portENTER_CRITICAL(&fbMux);
      fbHasLive = false;
      fbHasHistory = false;
      portEXIT_CRITICAL(&fbMux);
      if (client.connected()) {
        http.end();
        client.stop();
      }
      vTaskDelay(pdMS_TO_TICKS(200));
      continue;
    }

    // Đẩy đối tượng mới từ đồng hồ lên /config/<room>/profileId.json trước khi đọc về
    if (fbProfilePush && !deviceConnected) {
      fbProfilePush = false;
      uint8_t pIdx = profileIdx <= 2 ? profileIdx : 0;
      char cfgBody[24];
      snprintf(cfgBody, sizeof(cfgBody), "\"%s\"", kProfileIds[pIdx]);
      if (http.begin(client, urlCfgProf)) {
        http.addHeader("Content-Type", "application/json");
        int code = http.PUT((uint8_t*)cfgBody, strlen(cfgBody));
        http.end();
        if (code >= 200 && code < 300) {
          lastFbConfigProf = (int8_t)pIdx;
          lastCfgPollMs = millis();
        } else if (code <= 0) {
          client.stop();
        }
      }
    }

    // Kiểm tra cấu hình từ app trên Firebase (/config/<room>.json: profileId + resetStepsAt) mỗi 4s
    unsigned long nowMs = millis();
    if (!deviceConnected && !fbProfilePush && (lastCfgPollMs == 0 || nowMs - lastCfgPollMs >= 4000UL)) {
      lastCfgPollMs = nowMs;
      if (http.begin(client, urlCfgRoot)) {
        int code = http.GET();
        if (code == 200) {
          String body = http.getString();
          int pKey = body.indexOf("\"profileId\"");
          if (pKey >= 0) {
            int8_t remoteIdx = -1;
            for (int8_t i = 0; i < 3; i++) {
              char pat[20];
              snprintf(pat, sizeof(pat), "\"%s\"", kProfileIds[i]);
              if (body.indexOf(pat, pKey) >= 0) { remoteIdx = i; break; }
            }
            if (remoteIdx >= 0 && remoteIdx != lastFbConfigProf) {
              lastFbConfigProf = remoteIdx;
              if (remoteIdx != (int8_t)profileIdx) fbRemoteProfile = remoteIdx;
            }
          }
          int rKey = body.indexOf("\"resetStepsAt\"");
          if (rKey >= 0) {
            int colon = body.indexOf(':', rKey);
            if (colon >= 0) {
              int64_t remoteResetAt = strtoll(body.c_str() + colon + 1, nullptr, 10);
              if (!fbResetSynced) {
                lastFbResetAt = remoteResetAt;
                fbResetSynced = true;
              } else if (remoteResetAt > lastFbResetAt) {
                lastFbResetAt = remoteResetAt;
                remoteResetSteps = true;
              }
            }
          } else if (!fbResetSynced) {
            fbResetSynced = true;
          }
          int sKey = body.indexOf("\"sosInfo\"");
          if (sKey >= 0) {
            int q1 = body.indexOf('"', body.indexOf(':', sKey) + 1);
            if (q1 >= 0) {
              String parsed;
              for (int i = q1 + 1; i < (int)body.length() && parsed.length() < 245; i++) {
                char ch = body[i];
                if (ch == '\\' && i + 1 < (int)body.length()) {
                  char nxt = body[++i];
                  if (nxt == 'n') parsed += '\n';
                  else if (nxt == '"' || nxt == '\\') parsed += nxt;
                } else if (ch == '"') {
                  break;
                } else {
                  parsed += ch;
                }
              }
              if (parsed != lastFbSosInfo) {
                lastFbSosInfo = parsed;
                portENTER_CRITICAL(&sosInfoMux);
                strncpy(sosPendingBuf, parsed.c_str(), sizeof(sosPendingBuf) - 1);
                sosPendingBuf[sizeof(sosPendingBuf) - 1] = '\0';
                sosInfoPending = true;
                portEXIT_CRITICAL(&sosInfoMux);
              }
            }
          }
        } else if (code <= 0) {
          client.stop();
        }
        http.end();
      }
    }

    FirebaseSnapshot snap;
    bool doLive = false;
    bool doHist = false;
    portENTER_CRITICAL(&fbMux);
    if (fbHasLive || fbHasHistory) {
      snap = fbSnap;
      doLive = fbHasLive;
      doHist = fbHasHistory;
      fbHasLive = false;
      fbHasHistory = false;
    }
    portEXIT_CRITICAL(&fbMux);

    if (!doLive && !doHist) {
      vTaskDelay(pdMS_TO_TICKS(100));
      continue;
    }

    buildFirebaseJson(snap, json, sizeof(json));

    if (doLive && !deviceConnected) {
      if (http.begin(client, urlLive)) {
        http.addHeader("Content-Type", "application/json");
        int code = http.PUT((uint8_t*)json, strlen(json));
        http.end();
        bool ok = (code >= 200 && code < 300);
        if (!ok) {
          Serial.printf("[FIREBASE] PUT loi (%d)\n", code);
          if (code <= 0) client.stop();
        } else if (!fbOnline) {
          Serial.printf("[FIREBASE] Da bat dau gui du lieu Wi-Fi -> /devices/%s\n", kFirebaseRoom);
        }
        fbOnline = ok;
      }
    }

    if (doHist && !deviceConnected && WiFi.status() == WL_CONNECTED) {
      if (http.begin(client, urlHist)) {
        http.addHeader("Content-Type", "application/json");
        int code = http.POST((uint8_t*)json, strlen(json));
        http.end();
        if (code >= 200 && code < 300) {
          Serial.printf("[FIREBASE] Da luu lich su -> /history/%s\n", kFirebaseRoom);
        } else {
          Serial.printf("[FIREBASE] POST lich su loi (%d)\n", code);
          if (code <= 0) client.stop();
        }
      }
    }

    vTaskDelay(pdMS_TO_TICKS(50));
  }
}

void buildWifiUiView(UiWifiView& view, const char* savedPassOut[kWifiUiMaxSaved]) {
  memset(&view, 0, sizeof(view));
  view.enabled  = wifiEnabled;
  view.scanning = wifiUiScanning || (wifiState == WIFI_ST_SCANNING);
  view.notice   = wifiUiNotice;

  bool isConnected  = wifiEnabled && (wifiState == WIFI_ST_CONNECTED) && (WiFi.status() == WL_CONNECTED);
  bool isConnecting = wifiEnabled && (wifiState == WIFI_ST_CONNECTING);

  auto findScan = [](const char* ssid) -> int {
    for (int i = 0; i < scannedApCount; i++) {
      if (strcmp(scannedAps[i].ssid, ssid) == 0) return i;
    }
    return -1;
  };

  auto addSaved = [&](const char* ssid, const char* pass) {
    if (!ssid || ssid[0] == '\0' || view.savedCount >= kWifiUiMaxSaved) return;
    for (uint8_t i = 0; i < view.savedCount; i++) {
      if (strcmp(view.saved[i].ssid, ssid) == 0) return;
    }
    UiWifiNetItem& item = view.saved[view.savedCount];
    strncpy(item.ssid, ssid, sizeof(item.ssid) - 1);
    item.ssid[sizeof(item.ssid) - 1] = '\0';
    int si = findScan(ssid);
    item.inRange    = (si >= 0) || (isConnected && wifiTargetSsid == ssid);
    item.rssi       = (si >= 0) ? scannedAps[si].rssi : -100;
    item.isOpen     = (si >= 0) ? scannedAps[si].isOpen : (pass[0] == '\0');
    item.connected  = isConnected && (wifiTargetSsid == ssid);
    item.connecting = isConnecting && (wifiTargetSsid == ssid);
    if (savedPassOut) savedPassOut[view.savedCount] = pass;
    view.savedCount++;
  };

  if (wifiSavedSsid.length() > 0) addSaved(wifiSavedSsid.c_str(), wifiSavedPass.c_str());
  for (size_t k = 0; k < sizeof(kKnownNetworks) / sizeof(kKnownNetworks[0]); k++) {
    addSaved(kKnownNetworks[k].ssid, kKnownNetworks[k].pass);
  }

  for (int i = 0; i < scannedApCount && view.otherCount < kWifiUiMaxOther; i++) {
    bool alreadySaved = false;
    for (uint8_t s = 0; s < view.savedCount; s++) {
      if (strcmp(view.saved[s].ssid, scannedAps[i].ssid) == 0) { alreadySaved = true; break; }
    }
    if (alreadySaved) continue;
    UiWifiNetItem& item = view.other[view.otherCount++];
    strncpy(item.ssid, scannedAps[i].ssid, sizeof(item.ssid) - 1);
    item.ssid[sizeof(item.ssid) - 1] = '\0';
    item.rssi       = scannedAps[i].rssi;
    item.isOpen     = scannedAps[i].isOpen;
    item.inRange    = true;
    item.connected  = isConnected && (wifiTargetSsid == item.ssid);
    item.connecting = isConnecting && (wifiTargetSsid == item.ssid);
  }
}

void refreshWifiScreen(bool resetScroll = false) {
  UiWifiView view;
  buildWifiUiView(view, nullptr);
  watchUiUpdateWifi(view, resetScroll);
}

// ===================== ĐẨY DỮ LIỆU THẬT LÊN GIAO DIỆN LVGL =====================
Severity evalHrSpOnly() {
  const ProfileThresholds& p = kProfiles[profileIdx];
  Severity s = SEV_NORMAL;
  if (fingerDetected && beatAvg > 0) {
    if (beatAvg < p.hrLowAlert || beatAvg > p.hrHighAlert) s = SEV_DANGER;
    else if (beatAvg < p.hrLowWarn || beatAvg > p.hrHighWarn) s = SEV_CAUTION;
  }
  if (fingerDetected && spo2Val > 0) {
    if (spo2Val < p.spo2Alert) s = SEV_DANGER;
    else if (spo2Val < p.spo2Warn && s < SEV_CAUTION) s = SEV_CAUTION;
  }
  return s;
}

void refreshCurrentUi() {
  struct tm tmNow;
  if (getLocalTime(&tmNow, 5)) {
    UiClockSnapshot clk;
    clk.wday           = tmNow.tm_wday;
    clk.day            = tmNow.tm_mday;
    clk.month          = tmNow.tm_mon + 1;
    clk.year           = tmNow.tm_year + 1900;
    clk.hour           = tmNow.tm_hour;
    clk.min            = tmNow.tm_min;
    clk.sec            = tmNow.tm_sec;
    clk.steps          = stepCount;
    clk.tempC          = latestTempC;
    clk.bpm            = beatAvg;
    clk.spo2           = spo2Val;
    clk.fingerDetected = fingerDetected;
    clk.tempSeverity   = (uint8_t)evalTemp(latestTempC, kProfiles[profileIdx]);
    clk.hrSpSeverity   = (uint8_t)evalHrSpOnly();
    bool wifiOkNow     = wifiEnabled && (wifiState == WIFI_ST_CONNECTED) && (WiFi.status() == WL_CONNECTED);
    clk.wifiConnected  = wifiOkNow;
    clk.bleConnected   = deviceConnected;
    clk.batteryPct     = batteryPercent;
    clk.ntpSynced      = ntpSynced;
    watchUiUpdateClock(clk);
  }

  UiHealthSnapshot snap;
  snap.bpm            = beatAvg;
  snap.spo2           = spo2Val;
  snap.tempC          = latestTempC;
  snap.steps          = stepCount;
  snap.activity       = currentActivity.c_str();
  snap.profileLabel   = kProfiles[profileIdx].label;
  snap.fingerDetected = fingerDetected;
  snap.bleConnected   = deviceConnected;
  snap.batteryPct     = batteryPercent;
  snap.severity       = (uint8_t)evalOverall(latestTempC);
  watchUiUpdateHealthcare(snap);

  char wifiLine[32];
  formatWifiOptionLine(wifiLine, sizeof(wifiLine));
  bool wifiOk = wifiEnabled && (wifiState == WIFI_ST_CONNECTED) && (WiFi.status() == WL_CONNECTED);
  watchUiUpdateOption(kProfiles[profileIdx].label, wifiLine, wifiOk,
                      alertBuzzerEnabled, kBrightLevels[brightIdx],
                      deviceConnected, ntpSynced, batteryVoltage, batteryPercent);

  if (gCurrentScreen == UI_SCR_HISTORY) {
    refreshHistoryScreen();
  } else if (gCurrentScreen == UI_SCR_WIFI) {
    refreshWifiScreen(false);
  }
}

// ===================== XỬ LÝ 4 NÚT CỨNG CHO LVGL =====================
struct BtnState {
  uint8_t pin;
  bool pressed;
  bool longHandled;
  unsigned long pressStartMs;
};

BtnState btnMode   = { PIN_BTN_MODE,   false, false, 0 };
BtnState btnSelect = { PIN_BTN_SELECT, false, false, 0 };
BtnState btnEnter  = { PIN_BTN_ENTER,  false, false, 0 };
BtnState btnSos    = { PIN_BTN_SOS,    false, false, 0 };

void handleButtons() {
  unsigned long now = millis();
  static unsigned long lastPoll = 0;
  if (now - lastPoll < 20) return;
  lastPoll = now;

  // 1. MODE (IO7): Clock giữ 2s vào Menu | Trang khác bấm nhanh quay lại
  bool mDown = (digitalRead(btnMode.pin) == LOW);
  if (mDown && !btnMode.pressed) {
    btnMode.pressed = true;
    btnMode.longHandled = false;
    btnMode.pressStartMs = now;
  } else if (mDown && btnMode.pressed && !btnMode.longHandled && (now - btnMode.pressStartMs >= 2000)) {
    btnMode.longHandled = true;
    if (!screenOn) { screenOn = true; applyBacklight(); }
    if (!sosActive && gCurrentScreen == UI_SCR_CLOCK) {
      gMenuIndex = 0;
      beepShort(2900, 65);
      watchUiGoTo(UI_SCR_MENU, LV_SCR_LOAD_ANIM_MOVE_LEFT);
    }
  } else if (!mDown && btnMode.pressed) {
    if (!btnMode.longHandled) {
      if (!screenOn) {
        screenOn = true; applyBacklight(); beepShort(2800, 30);
      } else if (!sosActive) {
        if (gCurrentScreen == UI_SCR_MENU) {
          beepShort(2100, 30);
          watchUiGoTo(UI_SCR_CLOCK, LV_SCR_LOAD_ANIM_MOVE_RIGHT);
        } else if (gCurrentScreen == UI_SCR_WIFI || gCurrentScreen == UI_SCR_CONTACTS) {
          beepShort(2100, 30);
          refreshCurrentUi();
          watchUiGoTo(UI_SCR_OPTION, LV_SCR_LOAD_ANIM_MOVE_RIGHT);
        } else if (gCurrentScreen != UI_SCR_CLOCK) {
          beepShort(2100, 30);
          watchUiGoTo(UI_SCR_MENU, LV_SCR_LOAD_ANIM_MOVE_RIGHT);
        }
      }
    }
    btnMode.pressed = false;
  }

  // 2. SELECT (IO10): Di chuyển con trỏ (Menu/History/Option) | Tắt màn (Clock)
  bool sDown = (digitalRead(btnSelect.pin) == LOW);
  if (sDown && !btnSelect.pressed) {
    btnSelect.pressed = true;
    if (!screenOn) {
      screenOn = true; applyBacklight(); beepShort(2800, 30);
    } else if (sosActive) {
      watchUiScrollSosNext();
      beepShort(2500, 25);
    } else {
      if (gCurrentScreen == UI_SCR_CLOCK) {
        screenOn = false; applyBacklight(); beepShort(1800, 30);
      } else if (gCurrentScreen == UI_SCR_MENU) {
        uiSetMenuCursor(gMenuIndex + 1, true);
        beepShort(2600, 30);
      } else if (gCurrentScreen == UI_SCR_HISTORY) {
        if (uiHistCount > 0) uiHistViewPos = (uiHistViewPos + 1) % uiHistCount;
        refreshHistoryScreen();
        beepShort(2500, 25);
      } else if (gCurrentScreen == UI_SCR_OPTION) {
        uiSetOptionCursor(gOptionIndex + 1);
        beepShort(2600, 25);
      } else if (gCurrentScreen == UI_SCR_WIFI) {
        watchUiMoveWifiCursor(1);
        beepShort(2600, 25);
      } else if (gCurrentScreen == UI_SCR_CONTACTS) {
        watchUiScrollContactsNext();
        beepShort(2500, 25);
      }
    }
  } else if (!sDown) {
    btnSelect.pressed = false;
  }

  // 3. ENTER (IO11): Chọn mục (Menu/Option/WiFi) | Đang kêu cảnh báo: giữ 3s tắt hẳn | Bình thường: giữ 2s reset bước
  bool eDown = (digitalRead(btnEnter.pin) == LOW);
  bool alarmRinging = !sosActive && (fallDetected || (alertBuzzerEnabled && !alertMuted && evalOverall(latestTempC) == SEV_DANGER));
  if (eDown && !btnEnter.pressed) {
    btnEnter.pressed = true;
    btnEnter.longHandled = false;
    btnEnter.pressStartMs = now;
  } else if (eDown && btnEnter.pressed && !btnEnter.longHandled) {
    unsigned long heldMs = now - btnEnter.pressStartMs;
    if (alarmRinging) {
      if (heldMs >= 3000) {
        btnEnter.longHandled = true;
        alertMuted = true;
        noTone(PIN_BZ1);
        clearFallAlert();
        beepShort(1800, 120);
        refreshCurrentUi();
        Serial.println("[NUT ENTER] Giu 3s -> Da tat hoan toan coi canh bao");
      }
    } else if (heldMs >= 2000 && screenOn && !sosActive &&
               (gCurrentScreen == UI_SCR_HEALTHCARE || gCurrentScreen == UI_SCR_CLOCK)) {
      btnEnter.longHandled = true;
      resetStepCount();
      beepShort(3200, 120);
      refreshCurrentUi();
      Serial.println("[NUT ENTER] Da reset so buoc chan ve 0");
    }
  } else if (!eDown && btnEnter.pressed) {
    if (!btnEnter.longHandled && screenOn && !sosActive) {
      if (gCurrentScreen == UI_SCR_MENU) {
        beepShort(3100, 45);
        if (gMenuIndex == 0) {
          refreshCurrentUi();
          watchUiGoTo(UI_SCR_HEALTHCARE, LV_SCR_LOAD_ANIM_MOVE_LEFT);
        } else if (gMenuIndex == 1) {
          uiHistViewPos = 0;
          refreshHistoryScreen();
          watchUiGoTo(UI_SCR_HISTORY, LV_SCR_LOAD_ANIM_MOVE_LEFT);
        } else {
          refreshCurrentUi();
          watchUiGoTo(UI_SCR_OPTION, LV_SCR_LOAD_ANIM_MOVE_LEFT);
        }
      } else if (gCurrentScreen == UI_SCR_OPTION) {
        beepShort(3000, 45);
        if (gOptionIndex == 0) {
          profileIdx = (profileIdx + 1) % 3;
          prefs.putUChar("profile", profileIdx);
          if (configChar) {
            uint8_t cur = profileIdx;
            configChar->setValue(&cur, 1);
            if (deviceConnected) configChar->notify();
          }
          fbProfilePush = true;
          queueFirebaseIfNeeded(latestTempC, true);
          refreshCurrentUi();
        } else if (gOptionIndex == 1) {
          refreshWifiScreen(true);
          watchUiGoTo(UI_SCR_WIFI, LV_SCR_LOAD_ANIM_MOVE_LEFT);
          if (wifiEnabled && scannedApCount == 0) startWifiUiRefreshScan();
        } else if (gOptionIndex == 2) {
          alertBuzzerEnabled = !alertBuzzerEnabled;
          prefs.putBool("alert_bz", alertBuzzerEnabled);
          if (!alertBuzzerEnabled) noTone(PIN_BZ1);
          else alertMuted = false;
          refreshCurrentUi();
        } else if (gOptionIndex == 3) {
          brightIdx = (brightIdx + 1) % 3;
          prefs.putUChar("bright", brightIdx);
          applyBacklight();
          refreshCurrentUi();
        } else if (gOptionIndex == 4) {
          watchUiGoTo(UI_SCR_CONTACTS, LV_SCR_LOAD_ANIM_MOVE_LEFT);
        } else {
          resetStepCount();
          beepShort(3300, 100);
          refreshCurrentUi();
        }
      } else if (gCurrentScreen == UI_SCR_WIFI) {
        UiWifiRowMeta meta = watchUiGetSelectedWifiRow();
        if (meta.kind == WIFI_ROW_TOGGLE) {
          beepShort(3000, 45);
          setWifiEnabled(!wifiEnabled, true);
          refreshWifiScreen(false);
        } else if (meta.kind == WIFI_ROW_REFRESH) {
          beepShort(2800, 35);
          startWifiUiRefreshScan();
          refreshWifiScreen(false);
        } else if (meta.kind == WIFI_ROW_SAVED) {
          UiWifiView view;
          const char* savedPass[kWifiUiMaxSaved] = {};
          buildWifiUiView(view, savedPass);
          if (meta.index < view.savedCount) {
            beepShort(3000, 45);
            connectToWifiManual(view.saved[meta.index].ssid, savedPass[meta.index]);
            refreshWifiScreen(false);
          }
        } else if (meta.kind == WIFI_ROW_OTHER) {
          UiWifiView view;
          buildWifiUiView(view, nullptr);
          if (meta.index < view.otherCount) {
            if (view.other[meta.index].isOpen) {
              beepShort(3000, 45);
              connectToWifiManual(view.other[meta.index].ssid, "");
              refreshWifiScreen(false);
            } else {
              beepShort(1500, 90);
              setWifiUiNotice("Mang co mat khau!");
              refreshWifiScreen(false);
            }
          }
        }
      }
    }
    btnEnter.pressed = false;
  }

  // 4. SOS (IO15): Giữ 1.5s bật/tắt báo động khẩn cấp
  bool sosDown = (digitalRead(btnSos.pin) == LOW);
  if (sosDown && !btnSos.pressed) {
    btnSos.pressed = true;
    btnSos.longHandled = false;
    btnSos.pressStartMs = now;
  } else if (sosDown && btnSos.pressed && !btnSos.longHandled && (now - btnSos.pressStartMs >= 1500)) {
    btnSos.longHandled = true;
    sosActive = !sosActive;
    if (sosActive) {
      screenBeforeSos = gCurrentScreen;
      screenOn = true;
      applyBacklight();
      watchUiGoTo(UI_SCR_SOS, LV_SCR_LOAD_ANIM_FADE_ON);
    } else {
      noTone(PIN_BZ1);
      watchUiGoTo(screenBeforeSos, LV_SCR_LOAD_ANIM_FADE_ON);
    }
    Serial.printf("[NUT SOS] Trang thai SOS -> %s\n", sosActive ? "BAT" : "TAT");
    if (deviceConnected) sendBLE(latestTempC);
    else                 queueFirebaseIfNeeded(latestTempC, true);
  } else if (!sosDown) {
    btnSos.pressed = false;
  }
}

// ===================== SETUP =====================
void setup() {
  Serial.begin(115200);
#if ARDUINO_USB_CDC_ON_BOOT
  Serial.setTxTimeoutMs(0);
#endif
  unsigned long t0 = millis();
  while (!Serial && (millis() - t0 < 1500)) delay(10);

  pinMode(PIN_BTN_ENTER,  INPUT_PULLUP);
  pinMode(PIN_BTN_SELECT, INPUT_PULLUP);
  pinMode(PIN_BTN_MODE,   INPUT_PULLUP);
  pinMode(PIN_BTN_SOS,    INPUT_PULLUP);
  pinMode(PIN_BZ1, OUTPUT);

  analogReadResolution(12);
  analogSetPinAttenuation(PIN_T_VOLT, ADC_11db);
  updateBattery();

  // Khôi phục cấu hình từ Flash
  prefs.begin("health", false);
  uint8_t savedProf = prefs.getUChar("profile", 0);
  profileIdx = (savedProf <= 2) ? savedProf : 0;
  uint8_t savedBright = prefs.getUChar("bright", 0);
  brightIdx = (savedBright <= 2) ? savedBright : 0;
  alertBuzzerEnabled = prefs.getBool("alert_bz", true);
  wifiEnabled   = prefs.getBool("wifi_en", true);
  wifiSavedSsid = prefs.getString("wifi_ssid", "");
  wifiSavedPass = prefs.getString("wifi_pass", "");

  // Đèn nền PWM & màn hình tròn GC9A01
  ledcAttach(TFT_BLK, 5000, 8);
  applyBacklight();
  gfx->begin(40000000);
  gfx->fillScreen(0x0000);

  // LVGL 8.3.11
  lv_init();
  lv_disp_draw_buf_init(&drawBuf, lvBuf1, nullptr, 240 * 40);
  static lv_disp_drv_t dispDrv;
  lv_disp_drv_init(&dispDrv);
  dispDrv.hor_res  = 240;
  dispDrv.ver_res  = 240;
  dispDrv.flush_cb = myDispFlush;
  dispDrv.draw_buf = &drawBuf;
  lv_disp_drv_register(&dispDrv);

  initClockFromBuildTime();
  watchUiInit();
  applySosInfoRaw(prefs.getString("sos_info", ""), false);
  refreshCurrentUi();
  lv_timer_handler();

  // Bus I2C 100kHz
  Wire.begin(I2C_SDA, I2C_SCL);
  Wire.setClock(100000);
  Wire.setTimeOut(50);
  scanI2CDevices();

  if (particleSensor.begin(Wire, I2C_SPEED_STANDARD)) {
    maxOK = true;
    particleSensor.setup(0x1F, 4, 2, 400, 411, 4096);
    particleSensor.setPulseAmplitudeRed(0x0A);
    Wire.setClock(100000);
    Serial.println("[OK] MAX30102 khoi tao thanh cong!");
  } else {
    Serial.println("[LOI] Khong tim thay MAX30102 (0x57)!");
  }

  if (initMPU6050()) {
    mpuOK = true;
    Serial.printf("[OK] MPU6050 khoi tao thanh cong (0x%02X)!\n", mpuAddr);
  } else {
    Serial.println("[LOI] Khong tim thay MPU6050!");
  }

  if (beginMLX()) {
    mlxOK = true;
    Serial.println("[OK] MLX90614 khoi tao thanh cong!");
  } else {
    Serial.println("[LOI] Khong tim thay MLX90614 (0x5A)!");
  }

  // Khởi động BLE, Wi-Fi (không chặn) và tác vụ đẩy Firebase trên Core 0
  setupBLE();
  setWifiEnabled(wifiEnabled, false);
  xTaskCreatePinnedToCore(firebaseUploadTask, "fb_upload", 10240, nullptr, 1, nullptr, 0);

  beepShort(2731, 60);
}

// ===================== LOOP =====================
void loop() {
  // 1. LVGL
  static unsigned long lastLvTick = 0;
  unsigned long now = millis();
  if (lastLvTick == 0) lastLvTick = now;
  lv_tick_inc(now - lastLvTick);
  lastLvTick = now;
  lv_timer_handler();

  // 2. Nút cứng, Wi-Fi không chặn, MAX30102 FIFO, xả BLE offline
  handleButtons();
  updateWifiManager();
  updateMAX30102();
  flushNextOfflineRecord();

  if (ntpJustSyncedLog) {
    ntpJustSyncedLog = false;
    struct tm tmSync;
    if (getLocalTime(&tmSync, 10)) {
      Serial.printf("[NTP] Dong bo thanh cong tu NIST! Gio VN: %02d:%02d:%02d %02d/%02d/%04d\n",
                    tmSync.tm_hour, tmSync.tm_min, tmSync.tm_sec,
                    tmSync.tm_mday, tmSync.tm_mon + 1, tmSync.tm_year + 1900);
    }
  }

  if (sosInfoPending) {
    char copyBuf[256];
    portENTER_CRITICAL(&sosInfoMux);
    strncpy(copyBuf, sosPendingBuf, sizeof(copyBuf) - 1);
    copyBuf[sizeof(copyBuf) - 1] = '\0';
    sosInfoPending = false;
    portEXIT_CRITICAL(&sosInfoMux);
    String nextInfo(copyBuf);
    if (nextInfo != sosInfoRaw) {
      applySosInfoRaw(nextInfo, true);
      uiDirty = true;
      Serial.printf("[SYNC] Da cap nhat SOS/Lien he (%u khach)\n", (unsigned)gSosContactCount);
    }
  }

  if (remoteResetSteps) {
    remoteResetSteps = false;
    resetStepCount();
    beepShort(3200, 100);
    Serial.println("[SYNC] Da reset so buoc chan theo yeu cau tu app");
  }

  if (fbRemoteProfile >= 0 && fbRemoteProfile <= 2) {
    uint8_t nextProf = (uint8_t)fbRemoteProfile;
    fbRemoteProfile = -1;
    if (profileIdx != nextProf) {
      profileIdx = nextProf;
      prefs.putUChar("profile", nextProf);
      if (configChar) configChar->setValue(&nextProf, 1);
      uiDirty = true;
      queueFirebaseIfNeeded(latestTempC, true);
      Serial.printf("[FIREBASE] Dong bo doi tuong -> %s\n", kProfiles[nextProf].label);
    }
  }

  if (uiDirty) {
    uiDirty = false;
    refreshCurrentUi();
  }

  // 3. Đọc MPU6050 6 trục ở 50Hz (5 trạng thái vận động + phát hiện té ngã 4 pha)
  if (mpuOK && (millis() - lastAccelSample >= 20)) {
    lastAccelSample = millis();
    ImuSample imu;
    if (readMPU6050Full(imu)) {
      accelMagnitude = imu.aMag * 9.80665f; // Giữ đơn vị m/s^2 tương thích log & BLE cũ
      processMPU6050Sample(imu);
    }
  }

  // 4. Cập nhật đồng hồ, cảm biến, LVGL và BLE mỗi 1 giây
  if (tsLastReport == 0 || (millis() - tsLastReport >= REPORTING_PERIOD_MS)) {
    tsLastReport = millis();

    updateBattery();

    if (!mlxOK) mlxOK = mlx.begin(0x5A, &Wire);
    Wire.setClock(100000);
    latestTempC = readMLX();

    refreshCurrentUi();
    pushUiHistory(latestTempC, false);

    if (deviceConnected) {
      sendBLE(latestTempC);
    } else {
      queueFirebaseIfNeeded(latestTempC, false);
      bool wifiReady = wifiEnabled && (wifiState == WIFI_ST_CONNECTED) && (WiFi.status() == WL_CONNECTED);
      if (!(wifiReady && fbOnline)) {
        recordOfflineIfNeeded(latestTempC);
      }
    }

    if (Serial && Serial.availableForWrite() >= 64) {
      struct tm tmNow;
      getLocalTime(&tmNow, 5);
      Serial.println("----------------------------------------");
      Serial.printf("Gio: %02d:%02d:%02d %02d/%02d/%04d (NTP:%s) | WiFi:%s | BLE:%s\n",
                    tmNow.tm_hour, tmNow.tm_min, tmNow.tm_sec,
                    tmNow.tm_mday, tmNow.tm_mon + 1, tmNow.tm_year + 1900,
                    ntpSynced ? "OK" : "--", wifiShortTag(),
                    deviceConnected ? "OK" : "Cho");
      Serial.printf("HR: %d bpm | SpO2: %d%% | T: %.1fC | Buoc: %d | Pin: %.2fV (%d%%)\n",
                    beatAvg, spo2Val, latestTempC, stepCount, batteryVoltage, batteryPercent);
    }
  }

  // 5. Còi báo động
  updateBuzzerAlarm(evalOverall(latestTempC));

  delay(5);
}

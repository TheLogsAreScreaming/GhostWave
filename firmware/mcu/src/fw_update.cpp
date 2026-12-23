#include "fw_update.h"

#if defined(ARDUINO_ARCH_ESP32)

#include <Arduino.h>
#include <esp_ota_ops.h>

// arduino-esp32 confirms a new firmware before setup() runs unless this says
// to wait. We wait: confirmFirmware() decides, once the radio is known to work.
extern "C" bool verifyRollbackLater() { return true; }

namespace gw {
namespace mcu {

namespace {

// A new firmware must run this long, radio working, before it is kept.
constexpr uint64_t kTrialMs = 20000;

class OtaSink : public gw::client::UpdateSink {
 public:
  uint32_t maxBytes() const override {
    const esp_partition_t* p = esp_ota_get_next_update_partition(nullptr);
    return p ? p->size : 0;
  }
  bool begin(uint32_t, std::string& err) override {
    abort();
    part_ = esp_ota_get_next_update_partition(nullptr);
    if (!part_) {
      err = "this board has no spare firmware slot";
      return false;
    }
    // Sequential writes: each flash block is erased as the image reaches it,
    // so nothing here stalls the radio and Bluetooth for seconds.
    const esp_err_t e = esp_ota_begin(part_, OTA_WITH_SEQUENTIAL_WRITES, &handle_);
    if (e != ESP_OK) {
      err = std::string("could not open the spare slot: ") + esp_err_to_name(e);
      part_ = nullptr;
      return false;
    }
    open_ = true;
    return true;
  }
  bool write(const uint8_t* p, size_t n, std::string& err) override {
    if (!open_) return false;
    const esp_err_t e = esp_ota_write(handle_, p, n);
    if (e != ESP_OK) {
      err = std::string("writing to flash failed: ") + esp_err_to_name(e);
      return false;
    }
    return true;
  }
  bool commit(std::string& err) override {
    if (!open_) return false;
    open_ = false;
    // esp_ota_end checks the image as the boot loader will: its header, every
    // segment and the checksum and hash appended at build time.
    esp_err_t e = esp_ota_end(handle_);
    if (e != ESP_OK) {
      err = e == ESP_ERR_OTA_VALIDATE_FAILED ? "not a firmware image for this chip"
                                             : std::string("could not finish: ") + esp_err_to_name(e);
      return false;
    }
    e = esp_ota_set_boot_partition(part_);
    if (e != ESP_OK) {
      err = std::string("could not select the new firmware: ") + esp_err_to_name(e);
      return false;
    }
    return true;
  }
  void abort() override {
    if (open_) esp_ota_abort(handle_);
    open_ = false;
  }

 private:
  const esp_partition_t* part_ = nullptr;
  esp_ota_handle_t handle_ = 0;
  bool open_ = false;
};

OtaSink g_sink;

bool onTrialNow() {
  esp_ota_img_states_t st;
  const esp_partition_t* run = esp_ota_get_running_partition();
  return run && esp_ota_get_state_partition(run, &st) == ESP_OK && st == ESP_OTA_IMG_PENDING_VERIFY;
}

bool g_checked = false, g_trial = false;

}  // namespace

gw::client::UpdateSink* updateSink() {
  // A board flashed with a one-slot layout has nowhere to put an update.
  return esp_ota_get_next_update_partition(nullptr) ? &g_sink : nullptr;
}

bool firmwareOnTrial() {
  if (!g_checked) g_trial = onTrialNow(), g_checked = true;
  return g_trial;
}

void confirmFirmware(uint64_t nowMs, bool radioOk) {
  if (!firmwareOnTrial()) return;
  static uint64_t since = 0;
  if (since == 0) since = nowMs ? nowMs : 1;
  if (!radioOk) {
    Serial.println("update: the radio did not start on the new firmware: going back to the old one");
    Serial.flush();
    delay(50);
    esp_ota_mark_app_invalid_rollback_and_reboot();   // does not return when a rollback is possible
    g_trial = false;                                  // nothing to go back to: keep running
    return;
  }
  if (nowMs - since < kTrialMs) return;
  if (esp_ota_mark_app_valid_cancel_rollback() == ESP_OK) Serial.println("update: the new firmware is confirmed");
  g_trial = false;
}

}  // namespace mcu
}  // namespace gw

#else   // boards with one firmware slot

namespace gw {
namespace mcu {

gw::client::UpdateSink* updateSink() { return nullptr; }
void confirmFirmware(uint64_t, bool) {}
bool firmwareOnTrial() { return false; }

}  // namespace mcu
}  // namespace gw

#endif

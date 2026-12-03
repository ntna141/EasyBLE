#include "../EasyBLE_Config.h"

#include <NimBLEDevice.h>

#include <atomic>

#include "../EasyBLE.h"
#include "../EasyBLE_Protocol.h"
#include "EasyBLE_Backend.h"

namespace {

class StreamServer : public NimBLEStreamServer {
public:
  using NimBLEStream::drainTx;
};

StreamServer deviceToPhoneStream;
StreamServer phoneToDeviceStream;
std::atomic<bool> rxOverflowed{false};
std::atomic<bool> sessionEnded{false};
std::atomic<uint16_t> pendingHandle{BLE_HS_CONN_HANDLE_NONE};
std::atomic<uint32_t> pendingSince{0};
std::atomic<uint16_t> encryptedHandle{BLE_HS_CONN_HANDLE_NONE};
bool lowPower = false;
bool connParamsDirty = false;
uint32_t connParamsAt = 0;

void requestConnParams() {
  connParamsDirty = true;
  connParamsAt = millis() + EasyBLEProtocol::ConnParamsDelayMs;
}

void applyConnParams() {
  NimBLEServer* server = NimBLEDevice::getServer();
  const uint16_t handle = deviceToPhoneStream.getPeerHandle();
  if (server == nullptr || handle == BLE_HS_CONN_HANDLE_NONE) {
    connParamsDirty = false;
    return;
  }
  if (!connParamsDirty || static_cast<int32_t>(millis() - connParamsAt) < 0) {
    return;
  }
  connParamsDirty = false;
  if (lowPower) {
    server->updateConnParams(handle, EasyBLEProtocol::IdleIntervalMin, EasyBLEProtocol::IdleIntervalMax,
                             EasyBLEProtocol::IdleLatency, EasyBLEProtocol::SupervisionTimeout);
  } else {
    server->updateConnParams(handle, EasyBLEProtocol::ActiveIntervalMin, EasyBLEProtocol::ActiveIntervalMax, 0,
                             EasyBLEProtocol::SupervisionTimeout);
  }
}

void discardSessionIo() {
  if (!deviceToPhoneStream.ready()) {
    deviceToPhoneStream.flush();
  }

  uint8_t discarded[64];
  while (phoneToDeviceStream.read(discarded, sizeof(discarded)) != 0) {
  }
}

void signalSessionEnded() {
  sessionEnded.store(true, std::memory_order_release);
}

class ServerCallbacks : public NimBLEServerCallbacks {
  void onConnect(NimBLEServer* server, NimBLEConnInfo& connInfo) override {
    const uint16_t connectionHandle = connInfo.getConnHandle();
    server->updatePhy(connectionHandle, BLE_GAP_LE_PHY_2M_MASK,
                      BLE_GAP_LE_PHY_2M_MASK, 0);
    server->setDataLen(connectionHandle, 251);
    pendingSince.store(millis(), std::memory_order_relaxed);
    pendingHandle.store(connectionHandle, std::memory_order_release);
  }

  void onDisconnect(NimBLEServer*, NimBLEConnInfo& connInfo, int) override {
    uint16_t expectedPending = connInfo.getConnHandle();
    pendingHandle.compare_exchange_strong(expectedPending,
                                          BLE_HS_CONN_HANDLE_NONE,
                                          std::memory_order_acq_rel);
    uint16_t expectedEncrypted = connInfo.getConnHandle();
    encryptedHandle.compare_exchange_strong(expectedEncrypted,
                                            BLE_HS_CONN_HANDLE_NONE,
                                            std::memory_order_acq_rel);
    if (deviceToPhoneStream.getPeerHandle() == connInfo.getConnHandle()) {
      signalSessionEnded();
    }
  }

  void onAuthenticationComplete(NimBLEConnInfo& connInfo) override {
    if (connInfo.isEncrypted()) {
      encryptedHandle.store(connInfo.getConnHandle(),
                            std::memory_order_release);
      return;
    }
    NimBLEServer* server = NimBLEDevice::getServer();
    if (server != nullptr) {
      server->disconnect(connInfo.getConnHandle());
    }
  }
};

ServerCallbacks serverCallbacks;

class StreamCallbacks : public NimBLECharacteristicCallbacks {
  void onSubscribe(NimBLECharacteristic*, NimBLEConnInfo& connInfo,
                   uint16_t subValue) override {
    if (subValue == 0) {
      signalSessionEnded();
    } else if (connInfo.isEncrypted()) {
      encryptedHandle.store(connInfo.getConnHandle(),
                            std::memory_order_release);
    }
  }
};

StreamCallbacks streamCallbacks;

NimBLEStream::RxOverflowAction onRxOverflow(const uint8_t*, size_t, void*) {
  rxOverflowed.store(true, std::memory_order_release);
  return NimBLEStream::DROP_NEW_DATA;
}

}  // namespace

bool EasyBLEBackend::begin(const char* deviceName, uint32_t txBufferSize,
                           uint32_t rxBufferSize) {
  rxOverflowed.store(false, std::memory_order_release);
  sessionEnded.store(false, std::memory_order_release);
  pendingHandle.store(BLE_HS_CONN_HANDLE_NONE, std::memory_order_release);
  encryptedHandle.store(BLE_HS_CONN_HANDLE_NONE, std::memory_order_release);
  connParamsDirty = false;

  NimBLEDevice::init(deviceName);
  NimBLEDevice::setMTU(247);
  NimBLEDevice::setSecurityAuth(/*bonding=*/true, /*mitm=*/false, /*sc=*/true);
  NimBLEDevice::setSecurityIOCap(BLE_HS_IO_NO_INPUT_OUTPUT);

  NimBLEServer* server = NimBLEDevice::createServer();
  server->setCallbacks(&serverCallbacks, false);
  server->advertiseOnDisconnect(true);

  NimBLEService* service =
      server->createService(NimBLEUUID(EasyBLEProtocol::ServiceUUID));
  NimBLECharacteristic* deviceToPhone = service == nullptr
      ? nullptr
      : service->createCharacteristic(
            NimBLEUUID(EasyBLEProtocol::DeviceToPhoneUUID),
            NIMBLE_PROPERTY::NOTIFY | NIMBLE_PROPERTY::READ |
                NIMBLE_PROPERTY::READ_ENC);
  NimBLECharacteristic* phoneToDevice = service == nullptr
      ? nullptr
      : service->createCharacteristic(
            NimBLEUUID(EasyBLEProtocol::PhoneToDeviceUUID),
            NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR |
                NIMBLE_PROPERTY::WRITE_ENC);

  if (deviceToPhone == nullptr || phoneToDevice == nullptr ||
      !deviceToPhoneStream.begin(deviceToPhone, txBufferSize, 0) ||
      !phoneToDeviceStream.begin(phoneToDevice, 0, rxBufferSize)) {
    deviceToPhoneStream.end();
    phoneToDeviceStream.end();
    NimBLEDevice::deinit(true);
    return false;
  }

  deviceToPhoneStream.setTimeout(0);
  phoneToDeviceStream.setRxOverflowCallback(onRxOverflow);
  deviceToPhoneStream.setCallbacks(&streamCallbacks);

  NimBLEAdvertising* advertising = NimBLEDevice::getAdvertising();
  advertising->enableScanResponse(true);
  advertising->addServiceUUID(EasyBLEProtocol::ServiceUUID);
  advertising->setName(deviceName);
  advertising->start();
  return true;
}

void EasyBLEBackend::end() {
  if (!NimBLEDevice::isInitialized()) {
    return;
  }
  NimBLEDevice::stopAdvertising();
  rxOverflowed.store(false, std::memory_order_release);
  sessionEnded.store(false, std::memory_order_release);
  pendingHandle.store(BLE_HS_CONN_HANDLE_NONE, std::memory_order_release);
  encryptedHandle.store(BLE_HS_CONN_HANDLE_NONE, std::memory_order_release);
  connParamsDirty = false;
  deviceToPhoneStream.end();
  phoneToDeviceStream.end();
  NimBLEDevice::deinit(true);
}

void EasyBLEBackend::poll() {
  if (rxInvalid() && !ready()) {
    signalSessionEnded();
  }

  if (sessionEnded.exchange(false, std::memory_order_acq_rel)) {
    if (deviceToPhoneStream.ready()) {
      // A new peer subscribed before loop() finished tearing down the previous
      // session. Disconnect to avoid mixing stale TX/RX buffers with it.
      disconnect();
    } else {
      discardSessionIo();
    }
    rxOverflowed.store(false, std::memory_order_release);
    didDisconnect();
  }

  if (rxInvalid()) {
    if (!EasyBLE._failed) {
      EasyBLE.fail();
    }
    return;
  }

  if (ready()) {
    // NimBLEStream can stop sending on larger writes and never retry. We picked a smaller chunk size to avoid this
    // Ask it to send whatever is still queued so a stalled write can finish.
    deviceToPhoneStream.drainTx();

    if (!EasyBLE._connected) {
      didConnect();
      requestConnParams();
    }
  }
  applyConnParams();

  const uint16_t pending = pendingHandle.load(std::memory_order_acquire);
  if (pending == BLE_HS_CONN_HANDLE_NONE) {
    return;
  }
  if (ready()) {
    pendingHandle.store(BLE_HS_CONN_HANDLE_NONE, std::memory_order_release);
    return;
  }
  if (millis() - pendingSince.load(std::memory_order_relaxed) >=
      EasyBLEProtocol::SetupTimeoutMs) {
    pendingHandle.store(BLE_HS_CONN_HANDLE_NONE, std::memory_order_release);
    NimBLEServer* server = NimBLEDevice::getServer();
    if (server != nullptr) {
      server->disconnect(pending);
    }
  }
}

void EasyBLEBackend::disconnect() {
  NimBLEServer* server = NimBLEDevice::getServer();
  const uint16_t peerHandle = deviceToPhoneStream.getPeerHandle();
  if (server != nullptr && peerHandle != BLE_HS_CONN_HANDLE_NONE) {
    server->disconnect(peerHandle);
  }
}

void EasyBLEBackend::setLowPower(bool enabled) {
  if (lowPower == enabled) {
    return;
  }
  lowPower = enabled;
  requestConnParams();
}

bool EasyBLEBackend::clearBonds() {
  if (!NimBLEDevice::isInitialized()) {
    return false;
  }
  return NimBLEDevice::deleteAllBonds();
}

bool EasyBLEBackend::ready() {
  if (sessionEnded.load(std::memory_order_acquire) ||
      !deviceToPhoneStream.ready() || !phoneToDeviceStream.ready()) {
    return false;
  }
  const uint16_t peer = deviceToPhoneStream.getPeerHandle();
  return peer != BLE_HS_CONN_HANDLE_NONE &&
         encryptedHandle.load(std::memory_order_acquire) == peer;
}

bool EasyBLEBackend::rxInvalid() {
  return rxOverflowed.load(std::memory_order_acquire);
}

size_t EasyBLEBackend::write(const uint8_t* data, size_t length) {
  if (!ready()) {
    return 0;
  }
  return deviceToPhoneStream.write(data, length);
}

size_t EasyBLEBackend::availableForWrite() {
  return deviceToPhoneStream.availableForWrite();
}

size_t EasyBLEBackend::read(uint8_t* buffer, size_t length) {
  return phoneToDeviceStream.read(buffer, length);
}

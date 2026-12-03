#pragma once

#include <Arduino.h>

#include "EasyBLE_Config.h"
#include "EasyBLE_Protocol.h"

class EasyBLEChannel {
public:
  using EnabledHandler = void (*)(bool enabled);
  using RequestedHandler = void (*)();
  using ClosedHandler = void (*)(bool acked);

  void onEnabled(EnabledHandler handler);
  void onRequested(RequestedHandler handler);
  void onClosed(ClosedHandler handler);

  bool open(const uint8_t* descriptor, size_t length,
            size_t ringSize = EasyBLEDefaultChannelRing);
  size_t write(const uint8_t* data, size_t length);
  size_t availableForWrite() const;
  void close();
  bool isOpen() const;
  bool isEnabled() const;
  uint32_t droppedBytes() const;

private:
  friend class EasyBLEClass;

  struct Gap {
    size_t position;
    uint32_t bytes;
  };

  enum class State : uint8_t {
    Closed,
    Offered,
    Ready,
  };

  void pump(size_t floor);
  void handleControl(bool enabled);
  void reset();
  void releaseRing();
  bool emitFrame(uint8_t flags, const uint8_t* payload, size_t length,
                 size_t floor);
  size_t ringUsed() const;
  void ringPut(const uint8_t* data, size_t length);
  void ringGet(uint8_t* data, size_t length);
  void notifyEnabled(bool enabled);
  void notifyClosed(bool acked);

  State _state = State::Closed;
  uint8_t _descriptor[EasyBLEProtocol::DataMaxPayload] = {};
  uint8_t _descriptorLength = 0;
  bool _pendingHeader = false;
  bool _pendingEnd = false;
  bool _awaitingEndAck = false;
  uint32_t _offerStart = 0;
  uint32_t _endStart = 0;
  uint8_t* _ring = nullptr;
  size_t _ringCapacity = 0;
  size_t _head = 0;
  size_t _tail = 0;
  Gap* _gaps = nullptr;
  size_t _gapCapacity = 0;
  size_t _gapHead = 0;
  size_t _gapTail = 0;
  size_t _gapCount = 0;
  uint32_t _droppedTotal = 0;
  EnabledHandler _onEnabled = nullptr;
  RequestedHandler _onRequested = nullptr;
  ClosedHandler _onClosed = nullptr;
};

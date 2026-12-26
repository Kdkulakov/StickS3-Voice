#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum { BTSHOOT_STARTING, BTSHOOT_WAITING, BTSHOOT_PAIRING, BTSHOOT_READY, BTSHOOT_ERROR } BtShootStatus;

void btshoot_enter(int battery_level);
void btshoot_press(void);
BtShootStatus btshoot_status(void);
void bluetooth_start(void);
void projector_ble_screen(bool open);
int shutter_pairing_code(void);
int mac_pairing_code(void);
bool shutter_paired(void);
void shutter_forget(void);
bool mac_ble_connected(void);
bool mac_ble_paired(void);
void mac_ble_forget(void);
bool mac_ble_action(uint8_t action);
enum { MAC_INTERCOM_OPUS_BYTES = 120 };
bool mac_ble_intercom_ready(void);
int mac_ble_intercom_bitrate(void);
void mac_ble_intercom_start(uint8_t session);
void mac_ble_intercom_send(uint8_t session, uint8_t sequence, const uint8_t* opus, size_t size);
const char* mac_ble_status(void);
bool mac_remote_write(const uint8_t* data, size_t size);
void mac_remote_reset(void);

#ifdef __cplusplus
}
#endif

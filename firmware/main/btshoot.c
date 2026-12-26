#include "btshoot.h"

#include "esp_app_desc.h"
#include "esp_log.h"
#include "esp_random.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "host/ble_hs.h"
#include "host/ble_sm.h"
#include "host/ble_store.h"
#include "nvs.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "services/bas/ble_svc_bas.h"
#include "services/dis/ble_svc_dis.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"
#include <stdatomic.h>
#include <string.h>

static const char shutter_name[] = "StickS3";
static const char mac_name[] = "S3 Mac";
static const char projector_name[] = "S3 Projector";
// 8ee24020-bf7a-48ee-8a3c-62a3a38ae692 and characteristic ...4021.
static const ble_uuid128_t mac_uuid = BLE_UUID128_INIT(0x92,0xe6,0x8a,0xa3,0xa3,0x62,0x3c,0x8a,0xee,0x48,0x7a,0xbf,0x30,0x40,0xe2,0x8e);
static const ble_uuid128_t mac_io_uuid = BLE_UUID128_INIT(0x92,0xe6,0x8a,0xa3,0xa3,0x62,0x3c,0x8a,0xee,0x48,0x7a,0xbf,0x31,0x40,0xe2,0x8e);
enum { hid_appearance = 0x03c0 };
static const ble_uuid16_t hid_uuid = BLE_UUID16_INIT(0x1812);
static const ble_uuid16_t information_uuid = BLE_UUID16_INIT(0x2a4a);
static const ble_uuid16_t control_point_uuid = BLE_UUID16_INIT(0x2a4c);
static const ble_uuid16_t report_map_uuid = BLE_UUID16_INIT(0x2a4b);
static const ble_uuid16_t report_uuid = BLE_UUID16_INIT(0x2a4d);
static const ble_uuid16_t report_reference_uuid = BLE_UUID16_INIT(0x2908);

#define CONSUMER_REPORT_MAP(usage) { \
    0x05, 0x0c, /* Usage Page (Consumer) */ \
    0x09, 0x01, /* Usage (Consumer Control) */ \
    0xa1, 0x01, /* Collection (Application) */ \
    0x85, 0x01, /* Report ID 1 */ \
    0x09, usage, \
    0x15, 0x00, /* Logical Minimum 0 */ \
    0x25, 0x01, /* Logical Maximum 1 */ \
    0x75, 0x01, /* Report Size 1 */ \
    0x95, 0x01, /* Report Count 1 */ \
    0x81, 0x02, /* Input (Data, Variable, Absolute) */ \
    0x75, 0x07, /* Seven padding bits */ \
    0x81, 0x03, /* Input (Constant) */ \
    0xc0        /* End Collection */ \
}
static const uint8_t shutter_report_map[] = CONSUMER_REPORT_MAP(0xe9); // Volume Increment
static const uint8_t media_report_map[] = CONSUMER_REPORT_MAP(0xcd); // Play/Pause
#undef CONSUMER_REPORT_MAP
// Use two bits of the reserved keyboard byte for projector navigation, leaving
// the report length and standard keyboard fields unchanged for bonded hosts.
static const uint8_t keyboard_report_map[] = {
    0x05, 0x01, 0x09, 0x06, 0xa1, 0x01, 0x85, 0x01,
    0x05, 0x07, 0x19, 0xe0, 0x29, 0xe7, 0x15, 0x00, 0x25, 0x01,
    0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
    0x05, 0x0c, 0x0a, 0x23, 0x02, 0x0a, 0x24, 0x02, // AC Home, AC Back
    0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x02, 0x81, 0x02,
    0x75, 0x06, 0x95, 0x01, 0x81, 0x03,
    0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x15, 0x00, 0x25, 0x65,
    0x75, 0x08, 0x95, 0x06, 0x81, 0x00, 0xc0,
};
enum { projector_home_key = 0x01, projector_back_key = 0x02, projector_report_bytes = 8 };
static const uint8_t hid_information[] = {0x11, 0x01, 0x00, 0x00};
static const uint8_t report_reference[] = {0x01, 0x01}; // Report ID 1, Input Report
static const char pnp_id[] = {0x01, 0xe5, 0x02, 0x00, 0x00, 0x01, 0x00}; // Espressif Bluetooth vendor ID, prototype product

enum { mac_starting, mac_advertising, mac_linking, mac_error };
enum { intercom_part = 0x80, intercom_last = 0x81, intercom_end = 0x82, intercom_start = 0x83,
       mac_link_probe = 0x84, mac_media_key = 0x85, mac_media_capability = 0x86,
       projector_start = 0x87, projector_stop = 0x88, projector_key = 0x89, projector_status = 0x8a };
enum { projector_closed, projector_waiting, projector_connected, projector_error,
       projector_connecting, projector_reconnecting };
static atomic_int mac_status;
static atomic_bool mac_ready, mac_opened, mac_subscribed;
static atomic_bool mac_app_ready, mac_probe_pending;
static atomic_bool mac_media_via_app;
static atomic_uchar mac_media_pending;
static atomic_uchar mac_action;
static atomic_bool mac_intercom_enabled;
static atomic_bool mac_intercom_wideband;
static atomic_uint mac_intercom_mtu;
struct peer_slot {
    const char *space;
    ble_addr_t owner;
    atomic_bool saved, forget;
};
static struct peer_slot shutter_peer = { .space = "shutter" };
static struct peer_slot mac_peer = { .space = "macremote" };
static struct peer_slot projector_peer = { .space = "projectorbt" };
static atomic_int shutter_pin = -1, mac_pin = -1;
static atomic_bool projector_screen_open;
static atomic_int status = BTSHOOT_STARTING;
static atomic_int battery_level = -1;
static bool initialized;
static bool init_failed;

// Each advertising set has its own stable identity and connection. NimBLE owns these fields.
struct link {
    struct peer_slot *peer;
    uint8_t instance;
    uint16_t connection;
    bool configured, encrypted, subscribed, suspended, pressed;
};
static struct link shutter_link = { .peer = &shutter_peer, .instance = 0, .connection = BLE_HS_CONN_HANDLE_NONE };
static struct link mac_link = { .peer = &mac_peer, .instance = 1, .connection = BLE_HS_CONN_HANDLE_NONE };
static struct link projector_link = { .peer = &projector_peer, .instance = 2, .connection = BLE_HS_CONN_HANDLE_NONE };
static bool projector_session;
static bool projector_pairing;
static uint8_t projector_usage;
static int projector_last_status = -1;
static bool synced;
static uint8_t shutter_address_type;
static ble_addr_t mac_address;
static uint16_t report_handle;
static uint16_t mac_handle;
static struct ble_npl_event link_event;
static struct ble_npl_event press_event;
static struct ble_npl_event mac_event;
static struct ble_npl_event intercom_event;
static struct ble_npl_callout shutter_release_timer, mac_release_timer;
static struct ble_npl_callout projector_release_timer;
static struct ble_npl_callout link_retry;

struct intercom_packet {
    uint8_t session, sequence, size, control;
    uint8_t opus[MAC_INTERCOM_OPUS_BYTES];
};
enum { intercom_queue_depth = 2 };
static StaticQueue_t intercom_queue_storage;
static uint8_t intercom_queue_bytes[intercom_queue_depth * sizeof(struct intercom_packet)];
static QueueHandle_t intercom_queue;

void ble_store_config_init(void);
static bool refresh_security(struct link *link);
static void maintain_projector(bool force_status);
static bool send_projector_key(uint8_t usage);
static bool projector_active(void);
static bool refresh_projector_security(void);
static void projector_report(uint8_t usage, uint8_t report[projector_report_bytes]);

static void update_status(void)
{
    atomic_store(&status, shutter_link.connection == BLE_HS_CONN_HANDLE_NONE ? BTSHOOT_WAITING
        : shutter_link.subscribed && shutter_link.encrypted && !shutter_link.suspended ? BTSHOOT_READY : BTSHOOT_PAIRING);
}

static int hid_access(uint16_t conn, uint16_t attr, struct ble_gatt_access_ctxt *context, void *arg)
{
    struct link *link = conn == projector_link.connection ? &projector_link :
        conn == mac_link.connection ? &mac_link : &shutter_link;
    const bool keyboard = link == &projector_link;
    if (conn != link->connection ||
        (keyboard && (!atomic_load(&projector_screen_open) ||
            (!link->encrypted && (!projector_active() || !refresh_projector_security())))) ||
        (!keyboard && !link->encrypted && !refresh_security(link)))
        return BLE_ATT_ERR_INSUFFICIENT_AUTHOR;
    const ble_uuid_t *uuid = context->op == BLE_GATT_ACCESS_OP_READ_DSC
        ? context->dsc->uuid : context->chr->uuid;
    const uint8_t *value;
    size_t length;
    uint8_t byte;
    uint8_t keyboard_report[projector_report_bytes];
    switch (ble_uuid_u16(uuid)) {
    case 0x2a4a:
        value = hid_information;
        length = sizeof(hid_information);
        break;
    case 0x2a4b:
        value = keyboard ? keyboard_report_map : link == &mac_link ? media_report_map : shutter_report_map;
        length = keyboard ? sizeof(keyboard_report_map) : sizeof(shutter_report_map);
        break;
    case 0x2908:
        value = report_reference;
        length = sizeof(report_reference);
        break;
    case 0x2a4d:
        byte = link->pressed;
        if (keyboard) projector_report(projector_usage, keyboard_report);
        value = keyboard ? keyboard_report : &byte;
        length = keyboard ? sizeof(keyboard_report) : sizeof(byte);
        break;
    case 0x2a4c:
        if (OS_MBUF_PKTLEN(context->om) != 1) return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
        if (os_mbuf_copydata(context->om, 0, 1, &byte) || byte > 1) return BLE_ATT_ERR_VALUE_NOT_ALLOWED;
        link->suspended = byte == 0;
        if (keyboard) maintain_projector(false);
        else update_status();
        return 0;
    default:
        return BLE_ATT_ERR_UNLIKELY;
    }
    return os_mbuf_append(context->om, value, length) ? BLE_ATT_ERR_INSUFFICIENT_RES : 0;
}

static struct ble_gatt_dsc_def descriptors[] = {
    { .uuid = &report_reference_uuid.u, .att_flags = BLE_ATT_F_READ | BLE_ATT_F_READ_ENC, .access_cb = hid_access },
    { 0 },
};

static const struct ble_gatt_chr_def characteristics[] = {
    { .uuid = &information_uuid.u, .access_cb = hid_access, .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_READ_ENC },
    { .uuid = &report_map_uuid.u, .access_cb = hid_access, .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_READ_ENC },
    { .uuid = &control_point_uuid.u, .access_cb = hid_access, .flags = BLE_GATT_CHR_F_WRITE_NO_RSP | BLE_GATT_CHR_F_WRITE_ENC },
    { .uuid = &report_uuid.u, .access_cb = hid_access, .descriptors = descriptors,
      .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_READ_ENC | BLE_GATT_CHR_F_NOTIFY, .val_handle = &report_handle },
    { 0 },
};

static bool save_peer(struct peer_slot *slot, const ble_addr_t *peer);

static int mac_access(uint16_t conn, uint16_t attr, struct ble_gatt_access_ctxt *context, void *arg)
{
    if (conn != mac_link.connection || (!atomic_load(&mac_ready) && !refresh_security(&mac_link)))
        return BLE_ATT_ERR_INSUFFICIENT_AUTHOR;
    if (context->op == BLE_GATT_ACCESS_OP_READ_CHR) {
        if (!atomic_load(&mac_peer.saved)) {
            struct ble_gap_conn_desc peer;
            if (ble_gap_conn_find(conn, &peer) || !save_peer(&mac_peer, &peer.peer_id_addr))
                return BLE_ATT_ERR_INSUFFICIENT_AUTHOR;
        }
        atomic_store(&mac_opened, true);
        const uint8_t version = 1;
        return os_mbuf_append(context->om, &version, 1) ? BLE_ATT_ERR_INSUFFICIENT_RES : 0;
    }
    if (!atomic_load(&mac_opened)) return BLE_ATT_ERR_INSUFFICIENT_AUTHOR;
    uint8_t bytes[180];
    const uint16_t size = OS_MBUF_PKTLEN(context->om);
    if (!size || size > sizeof(bytes) || os_mbuf_copydata(context->om, 0, size, bytes))
        return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
    if (size == 1 && (bytes[0] == intercom_part || bytes[0] == intercom_start)) {
        atomic_store(&mac_intercom_wideband, bytes[0] == intercom_start);
        atomic_store(&mac_intercom_enabled, true);
        if (bytes[0] == intercom_start) {
            atomic_store(&mac_probe_pending, true);
            ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &mac_event);
        }
        return 0;
    }
    if (size == 1 && bytes[0] == mac_link_probe) {
        atomic_store(&mac_app_ready, true);
        return 0;
    }
    if (size == 1 && bytes[0] == mac_media_capability) {
        atomic_store(&mac_media_via_app, true);
        return 0;
    }
    if (size == 1 && bytes[0] == mac_media_key) {
        if (!mac_ble_connected() || !mac_link.encrypted || mac_link.suspended ||
            atomic_load(&mac_media_pending) >= 4) return BLE_ATT_ERR_INSUFFICIENT_RES;
        atomic_fetch_add(&mac_media_pending, 1);
        ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &mac_event);
        return 0;
    }
    if (size == 1 && (bytes[0] == projector_start || bytes[0] == projector_stop)) {
        projector_session = bytes[0] == projector_start;
        maintain_projector(true);
        return 0;
    }
    if (size == 2 && bytes[0] == projector_key)
        return send_projector_key(bytes[1]) ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
    return mac_remote_write(bytes, size) ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
}

static const struct ble_gatt_chr_def mac_characteristics[] = {
    { .uuid = &mac_io_uuid.u, .access_cb = mac_access, .val_handle = &mac_handle,
      .flags = BLE_GATT_CHR_F_NOTIFY |
               BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_READ_ENC | BLE_GATT_CHR_F_READ_AUTHEN |
               BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_ENC | BLE_GATT_CHR_F_WRITE_AUTHEN },
    { 0 },
};

// Keep the three attribute handles preceding Mac control stable for bonded hosts.
// This service only reports the firmware version over an authenticated link.
static const ble_uuid128_t version_service = BLE_UUID128_INIT(0x92,0xe6,0x8a,0xa3,0xa3,0x62,0x3c,0x8a,0xee,0x48,0x7a,0xbf,0x40,0x40,0xe2,0x8e);
static const ble_uuid16_t revision_uuid = BLE_UUID16_INIT(0x2a26);

static int version_access(uint16_t conn, uint16_t attr, struct ble_gatt_access_ctxt *context, void *arg)
{
    const char *version = esp_app_get_description()->version;
    return os_mbuf_append(context->om, version, strlen(version)) ? BLE_ATT_ERR_INSUFFICIENT_RES : 0;
}

static const struct ble_gatt_chr_def version_characteristics[] = {
    { .uuid = &revision_uuid.u, .access_cb = version_access,
      .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_READ_ENC | BLE_GATT_CHR_F_READ_AUTHEN },
    { 0 },
};

static const struct ble_gatt_svc_def services[] = {
    { .type = BLE_GATT_SVC_TYPE_PRIMARY, .uuid = &hid_uuid.u, .characteristics = characteristics },
    { .type = BLE_GATT_SVC_TYPE_PRIMARY, .uuid = &version_service.u, .characteristics = version_characteristics },
    { .type = BLE_GATT_SVC_TYPE_PRIMARY, .uuid = &mac_uuid.u, .characteristics = mac_characteristics },
    { 0 },
};

static int gap_event(struct ble_gap_event *event, void *arg);

static bool save_peer(struct peer_slot *slot, const ble_addr_t *peer)
{
    nvs_handle_t handle;
    if (nvs_open(slot->space, NVS_READWRITE, &handle)) return false;
    esp_err_t result = peer ? nvs_set_blob(handle, "peer", peer, sizeof(*peer)) : nvs_erase_key(handle, "peer");
    if (!result || result == ESP_ERR_NVS_NOT_FOUND) result = nvs_commit(handle);
    nvs_close(handle);
    if (result) return false;
    if (peer) slot->owner = *peer;
    atomic_store(&slot->saved, peer != NULL);
    return true;
}

static int load_identity(const char *space, ble_addr_t *address)
{
    nvs_handle_t handle;
    esp_err_t error = nvs_open(space, NVS_READWRITE, &handle);
    if (error) return error;

    address->type = BLE_ADDR_RANDOM;
    size_t size = sizeof(address->val);
    error = nvs_get_blob(handle, "identity", address->val, &size);
    if (error == ESP_ERR_NVS_NOT_FOUND) {
        error = ble_hs_id_gen_rnd(0, address);
        if (!error) error = nvs_set_blob(handle, "identity", address->val, sizeof(address->val));
        if (!error) error = nvs_commit(handle);
    } else if (!error && size != sizeof(address->val)) {
        error = ESP_ERR_INVALID_SIZE;
    }
    nvs_close(handle);
    return error;
}

static bool can_pair(const struct peer_slot *slot, const ble_addr_t *peer)
{
    return !atomic_load(&slot->saved) || !ble_addr_cmp(peer, &slot->owner);
}

static bool forget_peer(struct peer_slot *slot, const struct peer_slot *other)
{
    if (!atomic_exchange(&slot->forget, false) || !atomic_load(&slot->saved)) return false;
    const ble_addr_t previous = slot->owner;
    if (!save_peer(slot, NULL)) return false;
    if (!atomic_load(&other->saved) || ble_addr_cmp(&previous, &other->owner))
        ble_store_util_delete_peer(&previous);
    return true;
}

static int notify_button(const struct link *link, uint8_t value)
{
    struct os_mbuf *packet = ble_hs_mbuf_from_flat(&value, 1);
    if (!packet) return BLE_HS_ENOMEM;
    return ble_gatts_notify_custom(link->connection, report_handle, packet);
}

static struct ble_npl_callout *release_timer(const struct link *link)
{
    return link == &mac_link ? &mac_release_timer : &shutter_release_timer;
}

static void release_button(struct ble_npl_event *event)
{
    struct link *link = ble_npl_event_get_arg(event);
    if (!link->pressed) return;
    if (link->connection == BLE_HS_CONN_HANDLE_NONE || !link->encrypted ||
        (link != &mac_link && !link->subscribed) ||
        !notify_button(link, 0)) {
        link->pressed = false;
        if (link == &mac_link && atomic_load(&mac_media_pending))
            ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &mac_event);
    } else {
        ble_npl_callout_reset(release_timer(link), ble_npl_time_ms_to_ticks32(30));
    }
}

static bool send_hid_press(struct link *link)
{
    if (!link->pressed && !notify_button(link, 1)) {
        link->pressed = true;
        ble_npl_callout_reset(release_timer(link), ble_npl_time_ms_to_ticks32(55));
        return true;
    }
    return false;
}

static void press_button(struct ble_npl_event *event)
{
    if (btshoot_status() == BTSHOOT_READY) send_hid_press(&shutter_link);
}

static int notify_mac(const void *data, size_t size)
{
    struct os_mbuf *packet = ble_hs_mbuf_from_flat(data, size);
    return packet ? ble_gatts_notify_custom(mac_link.connection, mac_handle, packet) : BLE_HS_ENOMEM;
}

static void send_mac_action(struct ble_npl_event *event)
{
    // Core Bluetooth can restore its own subscription without writing the CCCD.
    // Confirm the app receives notifications on the authenticated link itself.
    if (atomic_exchange(&mac_probe_pending, false) && atomic_load(&mac_ready) && atomic_load(&mac_opened)) {
        const uint8_t probe = mac_link_probe;
        notify_mac(&probe, 1);
    }
    // The Mac confirms a live HID interface before using this path. Its cached
    // subscription may not generate a GAP event after the peripheral restarts.
    if (atomic_load(&mac_media_pending) && !mac_link.pressed) {
        atomic_fetch_sub(&mac_media_pending, 1);
        if (mac_ble_connected() && (!mac_link.encrypted || mac_link.suspended || !send_hid_press(&mac_link))) {
            const uint8_t fallback = mac_media_key;
            notify_mac(&fallback, 1);
            if (atomic_load(&mac_media_pending)) ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &mac_event);
        }
    }
    const uint8_t action = atomic_exchange(&mac_action, 0);
    if (!action || !mac_ble_connected()) return;
    if (action == 4 && !atomic_load(&mac_media_via_app) && mac_link.subscribed &&
        mac_link.encrypted && !mac_link.suspended) {
        send_hid_press(&mac_link);
        return;
    }
    notify_mac(&action, 1);
}

static void notify_intercom_packet(const struct intercom_packet *packet)
{
    if (!packet->size) {
        const uint8_t control[] = { packet->control, packet->session };
        notify_mac(control, sizeof(control));
        return;
    }
    // The default ATT MTU still works by sending several fragments of one Opus frame.
    const size_t header_size = 4;
    const uint16_t mtu = ble_att_mtu(mac_link.connection);
    if (mtu <= 3 + header_size) return;
    const size_t capacity = mtu - 3 - header_size;
    uint8_t bytes[4 + MAC_INTERCOM_OPUS_BYTES];
    bytes[1] = packet->session;
    bytes[2] = packet->sequence;
    for (size_t offset = 0; offset < packet->size; offset += capacity) {
        const size_t left = packet->size - offset;
        const size_t size = left < capacity ? left : capacity;
        bytes[0] = size == left ? intercom_last : intercom_part;
        bytes[3] = offset;
        memcpy(bytes + header_size, packet->opus + offset, size);
        if (notify_mac(bytes, header_size + size)) break;
    }
}

static void send_intercom(struct ble_npl_event *event)
{
    struct intercom_packet packet;
    while (xQueueReceive(intercom_queue, &packet, 0) == pdTRUE) {
        if (mac_ble_intercom_ready()) notify_intercom_packet(&packet);
    }
}

static int advertising_data(uint8_t instance, const struct ble_hs_adv_fields *fields, bool scan_response)
{
    uint8_t data[BLE_HS_ADV_MAX_SZ], length = 0;
    const int rc = ble_hs_adv_set_fields(fields, data, &length, sizeof(data));
    if (rc) return rc;
    struct os_mbuf *packet = ble_hs_mbuf_from_flat(data, length);
    if (!packet) return BLE_HS_ENOMEM;
    return scan_response ? ble_gap_ext_adv_rsp_set_data(instance, packet) :
                           ble_gap_ext_adv_set_data(instance, packet);
}

static bool projector_active(void)
{
    return projector_session && atomic_load(&projector_screen_open);
}

static bool projector_peer_allowed(const ble_addr_t *peer)
{
    return can_pair(&projector_peer, peer) &&
        (!atomic_load(&mac_peer.saved) || ble_addr_cmp(peer, &mac_peer.owner)) &&
        (!atomic_load(&shutter_peer.saved) || ble_addr_cmp(peer, &shutter_peer.owner));
}

static bool begin_projector_pairing(void)
{
    // NimBLE chooses I/O capabilities for the host. Limit this pairing mode to
    // the projector's security procedure while existing bonds stay encrypted.
    if ((mac_link.connection != BLE_HS_CONN_HANDLE_NONE && !mac_link.encrypted) ||
        (shutter_link.connection != BLE_HS_CONN_HANDLE_NONE && !shutter_link.encrypted)) return false;
    projector_pairing = true;
    ble_hs_cfg.sm_io_cap = BLE_SM_IO_CAP_NO_IO;
    ble_hs_cfg.sm_mitm = 0;
    return true;
}

static void end_projector_pairing(void)
{
    if (!projector_pairing) return;
    ble_hs_cfg.sm_io_cap = BLE_SM_IO_CAP_DISP_ONLY;
    ble_hs_cfg.sm_mitm = 1;
    projector_pairing = false;
}

static bool refresh_projector_security(void)
{
    struct ble_gap_conn_desc peer;
    projector_link.encrypted = !ble_gap_conn_find(projector_link.connection, &peer) &&
        peer.sec_state.encrypted && peer.sec_state.bonded &&
        projector_peer_allowed(&peer.peer_id_addr) &&
        (atomic_load(&projector_peer.saved) || save_peer(&projector_peer, &peer.peer_id_addr));
    return projector_link.encrypted;
}

static bool projector_keyboard_ready(void)
{
    return projector_link.encrypted && projector_link.subscribed && !projector_link.suspended;
}

static void projector_report(uint8_t usage, uint8_t report[projector_report_bytes])
{
    memset(report, 0, projector_report_bytes);
    if (usage == projector_home_key || usage == projector_back_key) report[1] = usage;
    else report[2] = usage;
}

static int notify_projector(uint8_t usage)
{
    uint8_t report[projector_report_bytes];
    projector_report(usage, report);
    struct os_mbuf *packet = ble_hs_mbuf_from_flat(report, sizeof(report));
    return packet ? ble_gatts_notify_custom(projector_link.connection, report_handle, packet) : BLE_HS_ENOMEM;
}

static void release_projector_key(struct ble_npl_event *event)
{
    if (!projector_usage) return;
    if (projector_link.connection != BLE_HS_CONN_HANDLE_NONE && projector_link.encrypted &&
        projector_link.subscribed && notify_projector(0)) {
        ble_npl_callout_reset(&projector_release_timer, ble_npl_time_ms_to_ticks32(25));
    } else {
        projector_usage = 0;
    }
}

static bool send_projector_key(uint8_t usage)
{
    if (!projector_active() || !projector_keyboard_ready() ||
        (usage != projector_home_key && usage != projector_back_key &&
            usage != 0x28 && (usage < 0x4f || usage > 0x52))) return false;
    if (projector_usage) {
        if (notify_projector(0)) return false;
        projector_usage = 0;
    }
    if (notify_projector(usage)) return false;
    projector_usage = usage;
    ble_npl_callout_reset(&projector_release_timer, ble_npl_time_ms_to_ticks32(35));
    return true;
}

static void clear_projector_connection(void)
{
    end_projector_pairing();
    projector_link.connection = BLE_HS_CONN_HANDLE_NONE;
    projector_link.encrypted = projector_link.subscribed = projector_link.suspended = false;
    projector_usage = 0;
    ble_npl_callout_stop(&projector_release_timer);
}

static int projector_gap_event(struct ble_gap_event *event, void *arg)
{
    struct ble_gap_conn_desc peer;
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (event->connect.status) break;
        if (!projector_active() || projector_link.connection != BLE_HS_CONN_HANDLE_NONE) {
            ble_gap_terminate(event->connect.conn_handle, BLE_ERR_REM_USER_CONN_TERM);
            return 0;
        }
        projector_link.connection = event->connect.conn_handle;
        if (!refresh_projector_security()) {
            if (!begin_projector_pairing()) {
                ble_gap_terminate(projector_link.connection, BLE_ERR_REM_USER_CONN_TERM);
                break;
            }
            const int rc = ble_gap_security_initiate(projector_link.connection);
            if (rc && rc != BLE_HS_EALREADY) {
                end_projector_pairing();
                ble_gap_terminate(projector_link.connection, BLE_ERR_REM_USER_CONN_TERM);
            }
        }
        break;
    case BLE_GAP_EVENT_DISCONNECT:
        if (event->disconnect.conn.conn_handle == projector_link.connection) clear_projector_connection();
        break;
    case BLE_GAP_EVENT_SUBSCRIBE:
        if (event->subscribe.conn_handle == projector_link.connection && event->subscribe.attr_handle == report_handle)
            projector_link.subscribed = event->subscribe.cur_notify;
        break;
    case BLE_GAP_EVENT_ENC_CHANGE:
        if (event->enc_change.conn_handle == projector_link.connection) {
            end_projector_pairing();
            if (event->enc_change.status || !refresh_projector_security()) {
                projector_link.encrypted = false;
                ble_gap_terminate(projector_link.connection, BLE_ERR_REM_USER_CONN_TERM);
            }
        }
        break;
    case BLE_GAP_EVENT_REPEAT_PAIRING:
        if (projector_active() && projector_pairing && event->repeat_pairing.conn_handle == projector_link.connection &&
            !ble_gap_conn_find(projector_link.connection, &peer) && projector_peer_allowed(&peer.peer_id_addr) &&
            (!event->repeat_pairing.cur_sc || event->repeat_pairing.new_sc) &&
            !ble_store_util_delete_peer(&peer.peer_id_addr)) return BLE_GAP_REPEAT_PAIRING_RETRY;
        return BLE_GAP_REPEAT_PAIRING_IGNORE;
    case BLE_GAP_EVENT_PASSKEY_ACTION:
        if (event->passkey.conn_handle == projector_link.connection)
            ble_gap_terminate(projector_link.connection, BLE_ERR_REM_USER_CONN_TERM);
        break;
    default:
        break;
    }
    maintain_projector(false);
    return 0;
}

static int configure_projector_advertising(void)
{
    ble_addr_t address;
    int rc = load_identity(projector_peer.space, &address);
    if (rc) return rc;
    const uint8_t instance = projector_link.instance;
    const struct ble_gap_ext_adv_params params = {
        .connectable = 1, .scannable = 1, .legacy_pdu = 1, .own_addr_type = BLE_OWN_ADDR_RANDOM,
        .primary_phy = BLE_HCI_LE_PHY_1M, .secondary_phy = BLE_HCI_LE_PHY_1M, .sid = instance,
        .itvl_min = 48, .itvl_max = 80,
    };
    rc = ble_gap_ext_adv_configure(instance, &params, NULL, projector_gap_event, NULL);
    if (rc) return rc;
    const struct ble_hs_adv_fields data = {
        .flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP,
        .uuids16 = &hid_uuid, .num_uuids16 = 1, .uuids16_is_complete = 1,
    };
    const struct ble_hs_adv_fields response = {
        .appearance = 0x03c1, .appearance_is_present = 1, // HID Keyboard
        .name = (const uint8_t *)projector_name, .name_len = sizeof(projector_name) - 1, .name_is_complete = 1,
    };
    rc = ble_gap_ext_adv_set_addr(instance, &address);
    if (!rc) rc = advertising_data(instance, &data, false);
    if (!rc) rc = advertising_data(instance, &response, true);
    if (rc) ble_gap_ext_adv_remove(instance);
    else projector_link.configured = true;
    return rc;
}

static void maintain_projector(bool force_status)
{
    if (!synced) return;
    int state = projector_closed;
    const uint8_t instance = projector_link.instance;
    if (!projector_active()) {
        if (ble_gap_ext_adv_active(instance)) ble_gap_ext_adv_stop(instance);
        if (projector_link.connection != BLE_HS_CONN_HANDLE_NONE) {
            if (projector_usage && projector_link.encrypted && !notify_projector(0)) projector_usage = 0;
            // Closing the Mac window stops input. Keep the bonded projector
            // connected while its tile stays open to avoid reconnecting.
            if (!atomic_load(&projector_screen_open) || !projector_link.encrypted)
                ble_gap_terminate(projector_link.connection, BLE_ERR_REM_USER_CONN_TERM);
        } else if (projector_link.configured && !ble_gap_ext_adv_remove(instance)) {
            projector_link.configured = false;
        }
    } else {
        state = projector_keyboard_ready() ? projector_connected :
            projector_link.connection != BLE_HS_CONN_HANDLE_NONE ? projector_connecting :
            atomic_load(&projector_peer.saved) ? projector_reconnecting : projector_waiting;
        if (projector_link.connection == BLE_HS_CONN_HANDLE_NONE && !ble_gap_ext_adv_active(instance)) {
            int rc = projector_link.configured ? 0 : configure_projector_advertising();
            if (!rc) rc = ble_gap_ext_adv_start(instance, 0, 0);
            if (rc) {
                state = projector_error;
                ESP_LOGW(projector_name, "Advertising failed: %d", rc);
                ble_npl_callout_reset(&link_retry, ble_npl_time_ms_to_ticks32(800));
            }
        }
    }
    if (mac_ble_connected() && (force_status || state != projector_last_status)) {
        const uint8_t message[] = {projector_status, state};
        if (!notify_mac(message, sizeof(message))) projector_last_status = state;
    }
}

static int configure_advertising(struct link *link)
{
    const bool mac = link == &mac_link;
    if (mac) {
        int rc = load_identity(mac_peer.space, &mac_address);
        if (!rc) rc = ble_hs_id_set_rnd(mac_address.val);
        if (rc) return rc;
    }
    const struct ble_gap_ext_adv_params params = {
        .connectable = 1,
        .scannable = 1,
        .legacy_pdu = 1,
        .own_addr_type = mac ? BLE_OWN_ADDR_RANDOM : shutter_address_type,
        .primary_phy = BLE_HCI_LE_PHY_1M,
        .secondary_phy = BLE_HCI_LE_PHY_1M,
        .sid = link->instance,
        .itvl_min = 48,
        .itvl_max = 80,
    };
    int rc = ble_gap_ext_adv_configure(link->instance, &params, NULL, gap_event, link);
    if (rc) return rc;

    const char *device_name = mac ? mac_name : shutter_name;
    const struct ble_hs_adv_fields data = {
        .flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP,
        .uuids16 = &hid_uuid, .num_uuids16 = 1, .uuids16_is_complete = 1,
        .uuids128 = mac ? &mac_uuid : NULL, .num_uuids128 = mac ? 1 : 0, .uuids128_is_complete = mac,
    };
    const struct ble_hs_adv_fields response = {
        .name = (const uint8_t *)device_name, .name_len = strlen(device_name), .name_is_complete = 1,
        .appearance = hid_appearance, .appearance_is_present = 1,
    };
    if (mac) rc = ble_gap_ext_adv_set_addr(link->instance, &mac_address);
    if (!rc) rc = advertising_data(link->instance, &data, false);
    if (!rc) rc = advertising_data(link->instance, &response, true);
    if (rc) ble_gap_ext_adv_remove(link->instance);
    else link->configured = true;
    return rc;
}

static void start_advertising(struct link *link)
{
    if (!synced || link->connection != BLE_HS_CONN_HANDLE_NONE || ble_gap_ext_adv_active(link->instance)) return;
    int rc = link->configured ? 0 : configure_advertising(link);
    if (!rc) rc = ble_gap_ext_adv_start(link->instance, 0, 0);
    if (link == &mac_link) atomic_store(&mac_status, rc ? mac_error : mac_advertising);
    else {
        if (rc) atomic_store(&status, BTSHOOT_ERROR);
        else update_status();
    }
    if (rc) {
        ESP_LOGW(link == &mac_link ? mac_name : shutter_name, "Advertising failed: %d", rc);
        ble_npl_callout_reset(&link_retry, ble_npl_time_ms_to_ticks32(800));
    }
}

static void maintain_links(struct ble_npl_event *event)
{
    if (!synced) return;
    if (forget_peer(&shutter_peer, &mac_peer) && shutter_link.connection != BLE_HS_CONN_HANDLE_NONE) {
        shutter_link.encrypted = false;
        update_status();
        ble_gap_terminate(shutter_link.connection, BLE_ERR_REM_USER_CONN_TERM);
    }
    if (forget_peer(&mac_peer, &shutter_peer) && mac_link.connection != BLE_HS_CONN_HANDLE_NONE) {
        mac_link.encrypted = false;
        atomic_store(&mac_ready, false);
        ble_gap_terminate(mac_link.connection, BLE_ERR_REM_USER_CONN_TERM);
    }
    const int level = atomic_load(&battery_level);
    if (level >= 0 && level <= 100) ble_svc_bas_battery_level_set(level);
    start_advertising(&mac_link);
    start_advertising(&shutter_link);
    maintain_projector(false);
}

static void clear_connection(struct link *link)
{
    if (link == &mac_link) {
        atomic_store(&mac_ready, false);
        atomic_store(&mac_opened, false);
        atomic_store(&mac_subscribed, false);
        atomic_store(&mac_app_ready, false);
        atomic_store(&mac_probe_pending, false);
        atomic_store(&mac_media_via_app, false);
        atomic_store(&mac_media_pending, 0);
        atomic_store(&mac_intercom_enabled, false);
        atomic_store(&mac_intercom_wideband, false);
        atomic_store(&mac_intercom_mtu, 0);
        xQueueReset(intercom_queue);
        atomic_store(&mac_action, 0);
        atomic_store(&mac_pin, -1);
        mac_remote_reset();
        projector_session = false;
        projector_last_status = -1;
        maintain_projector(false);
    } else {
        atomic_store(&shutter_pin, -1);
    }
    link->connection = BLE_HS_CONN_HANDLE_NONE;
    link->encrypted = link->subscribed = link->suspended = link->pressed = false;
    ble_npl_callout_stop(release_timer(link));
}

static bool refresh_security(struct link *link)
{
    struct ble_gap_conn_desc peer;
    const bool mac = link == &mac_link;
    const bool found = !ble_gap_conn_find(link->connection, &peer);
    link->encrypted = found && peer.sec_state.encrypted && peer.sec_state.bonded &&
        can_pair(link->peer, &peer.peer_id_addr) && (!mac || peer.sec_state.authenticated);
    if (mac) atomic_store(&mac_ready, link->encrypted);
    else {
        if (link->encrypted && !atomic_load(&shutter_peer.saved)) save_peer(&shutter_peer, &peer.peer_id_addr);
        update_status();
    }
    return link->encrypted;
}

static int gap_event(struct ble_gap_event *event, void *arg)
{
    struct link *link = arg;
    const bool mac = link == &mac_link;
    atomic_int *pin = mac ? &mac_pin : &shutter_pin;
    struct ble_gap_conn_desc peer;
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (event->connect.status != 0) {
            start_advertising(link);
            break;
        }
        if (projector_pairing) {
            ble_gap_terminate(event->connect.conn_handle, BLE_ERR_REM_USER_CONN_TERM);
            break;
        }
        if (link->connection != BLE_HS_CONN_HANDLE_NONE) {
            if (link->connection != event->connect.conn_handle)
                ble_gap_terminate(event->connect.conn_handle, BLE_ERR_REM_USER_CONN_TERM);
            break;
        }
        link->connection = event->connect.conn_handle;
        if (mac) atomic_store(&mac_status, mac_linking);
        else update_status();
        if (!refresh_security(link)) {
            const int rc = ble_gap_security_initiate(link->connection);
            if (rc && rc != BLE_HS_EALREADY) {
                ESP_LOGW(mac ? mac_name : shutter_name, "Could not start pairing: %d", rc);
                ble_gap_terminate(link->connection, BLE_ERR_REM_USER_CONN_TERM);
            }
        }
        break;
    case BLE_GAP_EVENT_DISCONNECT:
        if (event->disconnect.conn.conn_handle == link->connection) {
            clear_connection(link);
            start_advertising(link);
        }
        break;
    case BLE_GAP_EVENT_ADV_COMPLETE:
        start_advertising(link);
        break;
    case BLE_GAP_EVENT_MTU:
        if (mac && event->mtu.conn_handle == link->connection && event->mtu.channel_id == BLE_L2CAP_CID_ATT)
            atomic_store(&mac_intercom_mtu, event->mtu.value);
        break;
    case BLE_GAP_EVENT_SUBSCRIBE:
        if (event->subscribe.conn_handle != link->connection) break;
        if (event->subscribe.attr_handle == report_handle) {
            link->subscribed = event->subscribe.cur_notify;
            if (!mac) update_status();
        } else if (mac && event->subscribe.attr_handle == mac_handle) {
            atomic_store(&mac_subscribed, event->subscribe.cur_notify != 0);
            if (!event->subscribe.cur_notify) {
                atomic_store(&mac_app_ready, false);
                atomic_store(&mac_intercom_enabled, false);
            }
        }
        break;
    case BLE_GAP_EVENT_ENC_CHANGE:
        if (event->enc_change.conn_handle != link->connection) break;
        atomic_store(pin, -1);
        if (event->enc_change.status || !refresh_security(link)) {
            link->encrypted = false;
            if (mac) atomic_store(&mac_ready, false);
            else {
                update_status();
            }
            ble_gap_terminate(link->connection, BLE_ERR_REM_USER_CONN_TERM);
        }
        break;
    case BLE_GAP_EVENT_REPEAT_PAIRING:
        if (!projector_pairing && event->repeat_pairing.conn_handle == link->connection &&
            !ble_gap_conn_find(link->connection, &peer) && can_pair(link->peer, &peer.peer_id_addr) &&
            event->repeat_pairing.new_authenticated &&
            (!event->repeat_pairing.cur_sc || event->repeat_pairing.new_sc) &&
            !ble_store_util_delete_peer(&peer.peer_id_addr)) return BLE_GAP_REPEAT_PAIRING_RETRY;
        return BLE_GAP_REPEAT_PAIRING_IGNORE;
    case BLE_GAP_EVENT_PASSKEY_ACTION:
        if (event->passkey.conn_handle == link->connection && event->passkey.params.action == BLE_SM_IOACT_DISP) {
            if (ble_gap_conn_find(link->connection, &peer) || !can_pair(link->peer, &peer.peer_id_addr)) {
                ble_gap_terminate(link->connection, BLE_ERR_REM_USER_CONN_TERM);
                break;
            }
            const int code = esp_random() % 1000000;
            struct ble_sm_io io = { .action = BLE_SM_IOACT_DISP, .passkey = code };
            atomic_store(pin, code);
            if (ble_sm_inject_io(link->connection, &io)) ble_gap_terminate(link->connection, BLE_ERR_REM_USER_CONN_TERM);
        }
        break;
    }
    return 0;
}

static void on_sync(void)
{
    if (ble_hs_id_infer_auto(0, &shutter_address_type)) {
        atomic_store(&status, BTSHOOT_ERROR);
        atomic_store(&mac_status, mac_error);
        return;
    }
    synced = true;
    maintain_links(NULL);
}

static void on_reset(int reason)
{
    synced = false;
    mac_link.configured = shutter_link.configured = false;
    projector_link.configured = false;
    clear_projector_connection();
    atomic_store(&mac_status, mac_starting);
    clear_connection(&mac_link);
    clear_connection(&shutter_link);
    atomic_store(&status, BTSHOOT_STARTING);
    ESP_LOGW(shutter_name, "Bluetooth host reset: %d", reason);
}

static void host_task(void *arg)
{
    nimble_port_run();
    nimble_port_freertos_deinit();
}

static void load_peer(struct peer_slot *slot)
{
    nvs_handle_t handle;
    if (nvs_open(slot->space, NVS_READONLY, &handle)) return;
    size_t size = sizeof(slot->owner);
    atomic_store(&slot->saved, !nvs_get_blob(handle, "peer", &slot->owner, &size) && size == sizeof(slot->owner));
    nvs_close(handle);
}

static bool init(void)
{
    if (nimble_port_init() != ESP_OK) return false;
    ble_svc_gap_init();
    ble_svc_gatt_init();
    ble_svc_bas_init();
    ble_svc_dis_init();
    ble_svc_dis_model_number_set(shutter_name);
    ble_svc_dis_manufacturer_name_set("M5Stack");
    ble_svc_dis_pnp_id_set(pnp_id);
    if (ble_svc_gap_device_name_set(shutter_name) || ble_svc_gap_device_appearance_set(hid_appearance) ||
        ble_gatts_count_cfg(services) || ble_gatts_add_svcs(services)) {
        nimble_port_deinit();
        return false;
    }

    ble_hs_cfg.sync_cb = on_sync;
    ble_hs_cfg.reset_cb = on_reset;
    ble_hs_cfg.sm_io_cap = BLE_SM_IO_CAP_DISP_ONLY;
    ble_hs_cfg.sm_bonding = 1;
    ble_hs_cfg.sm_mitm = 1;
    ble_hs_cfg.sm_sc = 1;
    ble_hs_cfg.sm_our_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
    ble_hs_cfg.sm_their_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
    ble_hs_cfg.store_status_cb = ble_store_util_status_rr;
    ble_store_config_init();
    load_peer(&shutter_peer);
    load_peer(&mac_peer);
    load_peer(&projector_peer);
    ble_npl_event_init(&link_event, maintain_links, NULL);
    ble_npl_event_init(&press_event, press_button, NULL);
    ble_npl_event_init(&mac_event, send_mac_action, NULL);
    ble_npl_event_init(&intercom_event, send_intercom, NULL);
    intercom_queue = xQueueCreateStatic(intercom_queue_depth, sizeof(struct intercom_packet),
                                       intercom_queue_bytes, &intercom_queue_storage);
    if (ble_npl_callout_init(&shutter_release_timer, nimble_port_get_dflt_eventq(), release_button, &shutter_link))
        goto fail;
    if (ble_npl_callout_init(&mac_release_timer, nimble_port_get_dflt_eventq(), release_button, &mac_link))
        goto fail_mac_timer;
    if (ble_npl_callout_init(&link_retry, nimble_port_get_dflt_eventq(), maintain_links, NULL))
        goto fail_retry;
    if (ble_npl_callout_init(&projector_release_timer, nimble_port_get_dflt_eventq(), release_projector_key, NULL))
        goto fail_projector_timer;
    if (esp_nimble_enable(host_task) != ESP_OK) goto fail_host;
    return true;
fail_host:
    ble_npl_callout_deinit(&projector_release_timer);
fail_projector_timer:
    ble_npl_callout_deinit(&link_retry);
fail_retry:
    ble_npl_callout_deinit(&mac_release_timer);
fail_mac_timer:
    ble_npl_callout_deinit(&shutter_release_timer);
fail:
    nimble_port_deinit();
    return false;
}

void projector_ble_screen(bool open)
{
    if (atomic_exchange(&projector_screen_open, open) != open && initialized)
        ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &link_event);
}

void bluetooth_start(void)
{
    if (!initialized && !init_failed) {
        initialized = init();
        init_failed = !initialized;
        if (init_failed) {
            atomic_store(&status, BTSHOOT_ERROR);
            atomic_store(&mac_status, mac_error);
        }
    }
}

void btshoot_enter(int level)
{
    atomic_store(&battery_level, level);
    if (initialized) ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &link_event);
}

void btshoot_press(void)
{
    if (btshoot_status() == BTSHOOT_READY) ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &press_event);
}

BtShootStatus btshoot_status(void)
{
    return atomic_load(&status);
}

bool shutter_paired(void) { return atomic_load(&shutter_peer.saved); }
int mac_pairing_code(void) { return atomic_load(&mac_pin); }
int shutter_pairing_code(void) { return atomic_load(&shutter_pin); }
void shutter_forget(void)
{
    if (!initialized) return;
    atomic_store(&shutter_peer.forget, true);
    ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &link_event);
}

bool mac_ble_connected(void)
{
    return atomic_load(&mac_ready) && atomic_load(&mac_opened) &&
        (atomic_load(&mac_subscribed) || atomic_load(&mac_app_ready));
}

const char* mac_ble_status(void)
{
    if (mac_ble_connected()) return "connected";
    if (mac_pairing_code() >= 0) return "pin";
    switch (atomic_load(&mac_status)) {
        case mac_advertising: return "advertising";
        case mac_linking: return "linking";
        case mac_error: return "error";
        default: return "starting";
    }
}

bool mac_ble_paired(void) { return atomic_load(&mac_peer.saved); }

void mac_ble_forget(void)
{
    if (!initialized) return;
    atomic_store(&mac_peer.forget, true);
    ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &link_event);
}

bool mac_ble_action(uint8_t action)
{
    uint8_t vacant = 0;
    if (!initialized || action < 1 || action > 4 || !mac_ble_connected() ||
        !atomic_compare_exchange_strong(&mac_action, &vacant, action)) return false;
    ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &mac_event);
    return true;
}

bool mac_ble_intercom_ready(void)
{
    return mac_ble_connected() && atomic_load(&mac_intercom_enabled);
}

int mac_ble_intercom_bitrate(void)
{
    // Prefer 24 kb/s when the full 40 ms frame fits in one notification.
    return atomic_load(&mac_intercom_wideband) && atomic_load(&mac_intercom_mtu) >= MAC_INTERCOM_OPUS_BYTES + 7
        ? 24000 : 16000;
}

static void queue_intercom(const struct intercom_packet *packet)
{
    if (xQueueSend(intercom_queue, packet, 0) != pdTRUE) {
        if (packet->size) return;
        xQueueReset(intercom_queue);
        xQueueSend(intercom_queue, packet, 0);
    }
    ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &intercom_event);
}

void mac_ble_intercom_start(uint8_t session)
{
    if (!initialized || !session || !mac_ble_intercom_ready() || !atomic_load(&mac_intercom_wideband)) return;
    const struct intercom_packet packet = { .session = session, .control = intercom_start };
    queue_intercom(&packet);
}

void mac_ble_intercom_send(uint8_t session, uint8_t sequence, const uint8_t* opus, size_t size)
{
    if (!initialized || !session || size > MAC_INTERCOM_OPUS_BYTES || !mac_ble_intercom_ready()) return;
    struct intercom_packet packet = { .session = session, .sequence = sequence, .size = size, .control = intercom_end };
    if (size) memcpy(packet.opus, opus, size);
    queue_intercom(&packet);
}

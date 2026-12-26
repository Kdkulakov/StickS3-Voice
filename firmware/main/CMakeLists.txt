idf_component_register(SRCS "main.cpp" "diary.cpp" "usb.cpp" "network.cpp" "gateway.cpp" "settings.cpp" "weather.cpp" "btshoot.c" "macremote.cpp" "projector.cpp"
    EMBED_FILES "openai_probe.wav" "voice_test.pcm"
    INCLUDE_DIRS "." REQUIRES m5unified littlefs opus fvad esp_driver_usb_serial_jtag
    esp_http_client esp_websocket_client esp-tls esp_wifi esp_netif nvs_flash cjson esp_timer
    PRIV_REQUIRES esp_app_format bt esp_driver_rmt)

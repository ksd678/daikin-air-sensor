# 本文件在 <repo>/esp32/t3pro_hybrid/main/，仓库根要往上三级
set(SDK_DIR "${CMAKE_CURRENT_LIST_DIR}/../../..")

idf_component_register(
    SRCS "app_main.c"
         "gatt_miot.c"
         "sensors.c"
         "net.c"
         "calib.c"
         "led.c"
         "${SDK_DIR}/src/miot_beacon.c"
         "${SDK_DIR}/src/miot_crypto.c"
         "${SDK_DIR}/src/miot_auth.c"
         "${SDK_DIR}/src/miot_device.c"
         "${SDK_DIR}/src/miot_ag2.c"
         "${SDK_DIR}/src/miot_spec.c"
         "${SDK_DIR}/src/miot_props.c"
         "${SDK_DIR}/src/miot_profiles.c"
         "${SDK_DIR}/port/esp32/miot_port_esp32.c"
    INCLUDE_DIRS "." "${SDK_DIR}/include"
    PRIV_REQUIRES bt nvs_flash mbedtls esp_driver_gpio esp_driver_i2c esp_driver_uart
                  esp_wifi esp_event esp_netif esp_http_server app_update mqtt lwip esp_timer
)

cmake_minimum_required(VERSION 3.16)
include($ENV{IDF_PATH}/tools/cmake/project.cmake)
project(sticks3_voice)

# M5GFX board detection includes esp_psram.h with ESP32-S3 PSRAM enabled.
target_link_libraries(__idf_m5stack__m5gfx PRIVATE idf::esp_psram)

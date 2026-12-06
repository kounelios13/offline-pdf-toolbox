cmake_minimum_required(VERSION 3.22.1)
project(pdfium_isolated_jni LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

add_library(pdfium SHARED IMPORTED)
set_target_properties(
    pdfium
    PROPERTIES
    IMPORTED_LOCATION
    "${CMAKE_CURRENT_SOURCE_DIR}/../jniLibs/${ANDROID_ABI}/libpdfium.so"
)

add_library(
    pdfium_isolated_jni
    SHARED
    pdfium_isolated_jni.cpp
)

target_include_directories(
    pdfium_isolated_jni
    PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
)

# Enforce 16 KB ELF alignment (ADR-006)
target_link_options(
    pdfium_isolated_jni
    PRIVATE
    "-Wl,-z,max-page-size=16384"
)

target_link_libraries(
    pdfium_isolated_jni
    pdfium
    log
)

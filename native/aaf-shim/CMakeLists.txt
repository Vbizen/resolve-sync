cmake_minimum_required(VERSION 3.20)
project(resolve_aaf_shim LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

set(AMWA_AAF_SDK_ROOT "" CACHE PATH "Path to AMWA AAF SDK root (containing include/ and lib/)")

add_library(resolve_aaf_shim STATIC
    src/resolve_aaf_shim.cpp
)

target_include_directories(resolve_aaf_shim PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}/include
)

if(AMWA_AAF_SDK_ROOT AND EXISTS "${AMWA_AAF_SDK_ROOT}/include/AAF.h")
    message(STATUS "Building resolve_aaf_shim WITH AMWA AAF SDK at ${AMWA_AAF_SDK_ROOT}")
    target_compile_definitions(resolve_aaf_shim PRIVATE RESOLVE_SYNC_HAS_AMWA_AAF_SDK=1)
    target_include_directories(resolve_aaf_shim PRIVATE "${AMWA_AAF_SDK_ROOT}/include")
    find_library(AAF_LIB NAMES aaflib aaf HINTS "${AMWA_AAF_SDK_ROOT}/lib")
    find_library(AAFIID_LIB NAMES aafiid HINTS "${AMWA_AAF_SDK_ROOT}/lib")
    find_library(AAF_COM_LIB NAMES com-api HINTS "${AMWA_AAF_SDK_ROOT}/lib")
    if(AAF_LIB)
        target_link_libraries(resolve_aaf_shim PUBLIC ${AAF_LIB})
    endif()
    if(AAFIID_LIB)
        target_link_libraries(resolve_aaf_shim PUBLIC ${AAFIID_LIB})
    endif()
    if(AAF_COM_LIB)
        target_link_libraries(resolve_aaf_shim PUBLIC ${AAF_COM_LIB})
    endif()
else()
    message(STATUS "Building resolve_aaf_shim in validation/stub mode (pass -DAMWA_AAF_SDK_ROOT=... to link AMWA AAF SDK)")
endif()

enable_testing()
add_executable(aaf_shim_smoke_test tests/smoke_test.cpp)
target_link_libraries(aaf_shim_smoke_test PRIVATE resolve_aaf_shim)
add_test(NAME aaf_shim_smoke_test COMMAND aaf_shim_smoke_test)

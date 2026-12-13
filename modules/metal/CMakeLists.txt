cmake_minimum_required(VERSION 3.20)
project(odx_metal LANGUAGES OBJCXX)

if(NOT APPLE)
    message(STATUS "odx_metal is only built on Apple platforms")
    return()
endif()

add_library(odx_metal SHARED odx_metal.mm sift_metal.mm)
set_target_properties(odx_metal PROPERTIES
    CXX_STANDARD 17
    CXX_STANDARD_REQUIRED ON
    OBJCXX_STANDARD 17
    OBJCXX_STANDARD_REQUIRED ON
    MACOSX_RPATH ON
)
target_compile_options(odx_metal PRIVATE -O3 -fobjc-arc)
target_link_libraries(odx_metal PRIVATE
    "-framework Foundation"
    "-framework Metal"
    "-framework MetalPerformanceShaders"
)

install(TARGETS odx_metal LIBRARY DESTINATION lib)

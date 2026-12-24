cmake_minimum_required(VERSION 3.18)
project(citri_museglimmer15_rx7900xtx LANGUAGES C CXX)

# Honor the running Ruby's configured include paths and cache explicit overrides.
find_path(RUBY_HEADER_DIR ruby.h HINTS "${RUBY_HEADER_HINT}" NO_DEFAULT_PATH REQUIRED)
find_path(RUBY_ARCH_HEADER_DIR ruby/config.h HINTS "${RUBY_ARCH_HEADER_HINT}" NO_DEFAULT_PATH REQUIRED)

get_filename_component(root "${CMAKE_CURRENT_SOURCE_DIR}/../../../../.." ABSOLUTE)
set(llama_src "${root}/deps/llama.cpp")
set(BUILD_SHARED_LIBS OFF)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(GGML_BACKEND_DL OFF)
# Image input: build llama.cpp's mtmd library on its own, without video,
# with ggml's Vulkan backend for encoding on the GPU.
set(LLAMA_BUILD_MTMD ON)
option(CITRI_VISION_GPU "Encode images on the GPU, with ggml's Vulkan backend" ON)
set(GGML_VULKAN ${CITRI_VISION_GPU} CACHE BOOL "" FORCE)
set(MTMD_VIDEO OFF CACHE BOOL "" FORCE)
add_subdirectory("${llama_src}" llama EXCLUDE_FROM_ALL)
# mtmd uses the projector's memory without looking whether the device gave it,
# and so aborts the process. Build it from a copy that looks: opening then
# fails, and images can be read on the CPU.
set(unchecked "            ggml_backend_buffer_set_usage(model.buf.get(), GGML_BACKEND_BUFFER_USAGE_WEIGHTS);\n")
file(READ "${llama_src}/tools/mtmd/mtmd-model.cpp" original)
string(REPLACE "${unchecked}" "            if (!model.buf) throw std::runtime_error(\"the device refused the projector's memory\");\n${unchecked}" checked "${original}")
if(checked STREQUAL original)
    message(FATAL_ERROR "llama.cpp's mtmd-model.cpp has changed: see whether it checks model.buf now")
endif()
set(copy "${CMAKE_CURRENT_BINARY_DIR}/mtmd-model.cpp")
if(EXISTS "${copy}")
    file(READ "${copy}" previous)
endif()
if(NOT checked STREQUAL "${previous}")
    file(WRITE "${copy}" "${checked}")
endif()
get_target_property(mtmd_sources mtmd SOURCES)
list(REMOVE_ITEM mtmd_sources mtmd-model.cpp)
set_target_properties(mtmd PROPERTIES SOURCES "${mtmd_sources};${copy}")
find_package(Vulkan REQUIRED)
find_package(OpenMP REQUIRED COMPONENTS C)
# llama.cpp's image reader has every common format but WebP. On Windows,
# linked statically: the extension's directory is not searched for DLLs.
if(WIN32)
    set(webp_demux libwebpdemux.a)
    set(webp_decoder libwebpdecoder.a)
else()
    set(webp_demux webpdemux)
    set(webp_decoder webp)
endif()
find_path(WEBP_INCLUDE_DIR webp/demux.h REQUIRED)
find_library(WEBP_DEMUX NAMES ${webp_demux} REQUIRED)
find_library(WEBP_DECODER NAMES ${webp_decoder} REQUIRED)

add_library(citri_museglimmer15_rx7900xtx MODULE bindings.c compute.c weights.c vocab.c vision.c
    "${root}/src/compute.c" "${root}/src/compact.c" "${root}/src/weights.c")
set_target_properties(citri_museglimmer15_rx7900xtx PROPERTIES LINKER_LANGUAGE CXX)
target_include_directories(citri_museglimmer15_rx7900xtx PRIVATE "${root}/src" "${llama_src}/ggml/src" "${llama_src}/tools/mtmd"
    "${RUBY_HEADER_DIR}" "${RUBY_ARCH_HEADER_DIR}" "${WEBP_INCLUDE_DIR}")
target_link_libraries(citri_museglimmer15_rx7900xtx PRIVATE mtmd llama ggml "${WEBP_DEMUX}" "${WEBP_DECODER}" Vulkan::Vulkan OpenMP::OpenMP_C)
set_target_properties(citri_museglimmer15_rx7900xtx PROPERTIES PREFIX "" SUFFIX ".${RUBY_DLEXT}"
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    target_link_options(citri_museglimmer15_rx7900xtx PRIVATE "LINKER:--exclude-libs,ALL")
elseif(WIN32)
    # A DLL resolves rb_* symbols at link time, so link Ruby's import library.
    if(NOT RUBY_LIBRARY)
        message(FATAL_ERROR "Set RUBY_LIBRARY to the Ruby import library (rake passes it)")
    endif()
    target_link_libraries(citri_museglimmer15_rx7900xtx PRIVATE "${RUBY_LIBRARY}" pdh)
endif()

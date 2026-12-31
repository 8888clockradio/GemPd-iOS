# Gem + libpd for iOS.  See README.md; ./build.sh does the usual thing.
cmake_minimum_required(VERSION 3.24)
set(CMAKE_OSX_DEPLOYMENT_TARGET 15.0 CACHE STRING "")
project(GemPd C CXX OBJC OBJCXX)
set(CMAKE_CXX_STANDARD 14) # Gem still uses std::auto_ptr
set(CMAKE_CXX_EXTENSIONS ON)
set(CMAKE_C_STANDARD 11)
set(CMAKE_XCODE_GENERATE_SCHEME ON)

set(LIBPD ${CMAKE_CURRENT_SOURCE_DIR}/libpd CACHE PATH "libpd checkout")
set(PD ${LIBPD}/pure-data)
set(GEN ${CMAKE_CURRENT_BINARY_DIR}/generated)

# ---- libpd: same sources and flags as the libpd-ios target of libpd.xcodeproj
file(GLOB PD_SRC ${PD}/src/[dgmx]_*.c ${LIBPD}/libpd_wrapper/*.c ${LIBPD}/libpd_wrapper/util/*.c
  ${LIBPD}/objc/*.m ${PD}/extra/*/*.c)
list(FILTER PD_SRC EXCLUDE REGEX "d_fft_fftw|pd~/(pdsched|binarymsg)|/src/x_libpdreceive")
foreach(f audio audio_dummy inter inter_gui loader main net path print utf8)
  list(APPEND PD_SRC ${PD}/src/s_${f}.c)
endforeach()
add_library(pd STATIC ${PD_SRC})
target_include_directories(pd PUBLIC ${PD}/src ${LIBPD}/libpd_wrapper ${LIBPD}/libpd_wrapper/util ${LIBPD}/objc)
target_compile_definitions(pd PRIVATE PD PD_INTERNAL USEAPI_DUMMY HAVE_UNISTD_H HAVE_ALLOCA_H HAVE_MACHINE_ENDIAN_H LIBPD_EXTRA)
target_compile_options(pd PRIVATE -w $<$<COMPILE_LANGUAGE:OBJC>:-fobjc-arc>)
target_link_libraries(pd PUBLIC "-framework Foundation" "-framework AVFoundation" "-framework AudioToolbox")

# ---- Gem: unmodified upstream sources in gem/, iOS parts in backend/
set(PACKAGE_VERSION 0.94)
set(PKGVERSION_MAJOR 0)
set(PKGVERSION_MINOR 94)
set(PKGVERSION_BUGFIX 0)
set(PKGVERSION_CODENAME ios)
set(GEM_DEFAULT_WINDOW gemmetalwindow)
configure_file(gem/src/version.h.in ${GEN}/version_current.h @ONLY)
configure_file(gem/Gem-meta.pd.in ${GEN}/pd/Gem-meta.pd @ONLY)
configure_file(gem/abstractions/gemdefaultwindow.pd.in ${GEN}/pd/gemdefaultwindow.pd @ONLY)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS backend/gen_gl.py backend/MetalGL.h)
find_package(Python3 REQUIRED COMPONENTS Interpreter)
execute_process(COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/backend/gen_gl.py ${CMAKE_CURRENT_SOURCE_DIR}/gem/src/Gem/glew.h
  ${CMAKE_CURRENT_SOURCE_DIR}/backend/MetalGL.h ${GEN} COMMAND_ERROR_IS_FATAL ANY)

file(GLOB GEM_SRC gem/src/*/*.cpp gem/src/Particles/papi/*.cpp gem/src/Version.cpp gem/plugins/OBJ/*.cpp
  gem/plugins/imageIO/*.mm gem/plugins/filmAVF/*.m* gem/plugins/videoAVF/*.mm backend/*.cpp backend/*.mm)
# desktop windowing (its objects are abstractions here), GLEW's own loader, the no-FTGL font code
list(FILTER GEM_SRC EXCLUDE REGEX "gem/src/Output/|GemWinCreate|Gem/glew\\.cpp|TextBaseNone|MSVCMinGW|Controls/(gemwin|gemmouse|gemkeyboard|gemkeyname)\\.cpp")
# SysV shared memory is off limits in the iOS sandbox; [pix_vpaint] needs a CGL pbuffer; vertex_model is not built upstream either
list(FILTER GEM_SRC EXCLUDE REGEX "pix_share_|PBuffer|pix_vpaint|vertex_model")
add_library(gem STATIC ${GEM_SRC} ${GEN}/gemgl_stubs.c)
target_include_directories(gem PRIVATE backend gem/src ${GEN})
target_include_directories(gem PUBLIC $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/backend>)
target_compile_definitions(gem PRIVATE HAVE_CONFIG_H GEM_INTERNAL HAVE_VERSION_H PD)
target_compile_options(gem PRIVATE -w)
target_link_libraries(gem PUBLIC pd "-framework Metal" "-framework MetalKit" "-framework UIKit" "-framework CoreText"
  "-framework CoreGraphics" "-framework ImageIO" "-framework CoreMedia" "-framework CoreVideo" "-framework Accelerate"
  "-framework MobileCoreServices" "-framework QuartzCore")
foreach(f ${GEM_SRC})
  if(f MATCHES "/backend/.*\\.mm$")
    set_source_files_properties(${f} PROPERTIES COMPILE_OPTIONS "-fobjc-arc;-std=gnu++17")
  endif()
endforeach()

set_source_files_properties(gem/plugins/imageIO/imageIO.mm PROPERTIES
  COMPILE_OPTIONS "-include;MobileCoreServices/MobileCoreServices.h;-Wno-c++11-narrowing")

# ---- demo app
file(GLOB PATCHES app/*.pd app/*.vert app/*.frag gem/abstractions/*.pd)
list(APPEND PATCHES ${GEN}/pd/Gem-meta.pd ${GEN}/pd/gemdefaultwindow.pd ${CMAKE_CURRENT_SOURCE_DIR}/gem/examples/data/vera.ttf
  ${CMAKE_CURRENT_SOURCE_DIR}/app/Assets.xcassets)
add_executable(GemPd app/main.m ${PATCHES})
set_source_files_properties(${PATCHES} PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
set_target_properties(GemPd PROPERTIES MACOSX_BUNDLE ON
  MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/app/Info.plist
  XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER org.puredata.gempd
  XCODE_ATTRIBUTE_ASSETCATALOG_COMPILER_APPICON_NAME AppIcon
  XCODE_ATTRIBUTE_MARKETING_VERSION 1.0
  XCODE_ATTRIBUTE_CURRENT_PROJECT_VERSION 1
  XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
  XCODE_ATTRIBUTE_CODE_SIGN_STYLE Automatic)
target_compile_options(GemPd PRIVATE -fobjc-arc)
# Gem's objects register themselves from static constructors, so the linker must keep all of them
target_link_libraries(GemPd PRIVATE "$<LINK_LIBRARY:WHOLE_ARCHIVE,gem>")

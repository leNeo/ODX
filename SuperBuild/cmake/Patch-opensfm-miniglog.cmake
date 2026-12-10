set(common_cmake
    "${OPENSFM_SOURCE_DIR}/opensfm/src/cmake/OpenSfMCommon.cmake")

file(READ "${common_cmake}" contents)

set(old_glog_block
"# glog finding logic
find_package(glog QUIET CONFIG)
if(glog_FOUND)
  message(STATUS \"Using glog native CMake config (modern glog)\")
else()
  message(STATUS
    \"glog CMake config not found, using FindGlog.cmake \"
    \"(Ubuntu 20.04 compatibility)\"
  )
  find_package(Glog REQUIRED)
endif()")

set(new_glog_block
"# glog finding logic
find_package(glog QUIET CONFIG)
if(glog_FOUND)
  message(STATUS \"Using glog native CMake config (modern glog)\")
elseif(EXISTS \"\${CERES_ROOT_DIR}/include/ceres/internal/miniglog/glog/logging.h\")
  set(_opensfm_miniglog_dir \"\${CERES_ROOT_DIR}/include/ceres/internal/miniglog\")
  message(STATUS \"Using Ceres miniglog headers from \${_opensfm_miniglog_dir}\")
  set(GLOG_FOUND TRUE)
  set(GLOG_INCLUDE_DIR \"\${_opensfm_miniglog_dir}\" CACHE PATH \"Ceres miniglog include dir\" FORCE)
  set(GLOG_INCLUDE_DIRS \"\${_opensfm_miniglog_dir}\")
  set(GLOG_LIBRARIES \"\")
  if(NOT TARGET glog::glog)
    add_library(glog::glog INTERFACE IMPORTED)
    set_target_properties(glog::glog PROPERTIES
      INTERFACE_INCLUDE_DIRECTORIES \"\${_opensfm_miniglog_dir}\")
  endif()
else()
  message(STATUS
    \"glog CMake config not found, using FindGlog.cmake \"
    \"(Ubuntu 20.04 compatibility)\"
  )
  find_package(Glog REQUIRED)
endif()")

string(FIND "${contents}" "${old_glog_block}" old_pos)
string(FIND "${contents}" "${new_glog_block}" new_pos)

if(new_pos EQUAL -1)
    if(NOT old_pos EQUAL -1)
        string(REPLACE "${old_glog_block}" "${new_glog_block}" contents "${contents}")
        file(WRITE "${common_cmake}" "${contents}")
    else()
        message(FATAL_ERROR "Could not find the expected glog block in ${common_cmake}")
    endif()
endif()

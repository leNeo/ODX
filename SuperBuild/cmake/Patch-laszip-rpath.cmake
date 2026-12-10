# Idempotent patch: use @rpath instead of @executable_path/../lib on macOS so
# Python extensions (e.g. OpenSfM pypointcloud) resolve liblaszip via LC_RPATH
# even when SIP strips DYLD_LIBRARY_PATH.
set(MACROS_FILE "${SRC_DIR}/cmake/macros.cmake")
if(NOT EXISTS "${MACROS_FILE}")
  message(FATAL_ERROR "LASzip macros.cmake not found: ${MACROS_FILE}")
endif()

file(READ "${MACROS_FILE}" CONTENT)
set(OLD_STR "set_target_properties(\${_name} PROPERTIES INSTALL_NAME_DIR\n            \"@executable_path/../lib\")")
set(NEW_STR "set_target_properties(\${_name} PROPERTIES INSTALL_NAME_DIR\n            \"@rpath\")")

string(FIND "${CONTENT}" "${NEW_STR}" ALREADY_PATCHED)
if(NOT ALREADY_PATCHED EQUAL -1)
  message(STATUS "Patch-laszip-rpath: already applied")
else()
  string(FIND "${CONTENT}" "${OLD_STR}" FOUND_OLD)
  if(FOUND_OLD EQUAL -1)
    message(FATAL_ERROR "Patch-laszip-rpath: expected INSTALL_NAME_DIR block not found in ${MACROS_FILE}")
  endif()
  string(REPLACE "${OLD_STR}" "${NEW_STR}" CONTENT "${CONTENT}")
  file(WRITE "${MACROS_FILE}" "${CONTENT}")
  message(STATUS "Patch-laszip-rpath: updated INSTALL_NAME_DIR to @rpath")
endif()

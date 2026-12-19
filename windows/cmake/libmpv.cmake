# media_kit's 2023 runtime misses the ANGLE client extension check fixed in
# mpv 1d15686142. Without it, D3D11 frames cannot stay on the GPU.
set(mpv_archive "mpv-dev-x86_64-20261108-git-55d3feb45c.7z")
set(mpv_sha256 "7c147cb7ceaba717414e782ef4398de728f679db6e86daaa8aeb175670cb7994")
set(mpv_dll_sha256 "cd99c0f06abd0090a4d216f24755aefa2d7cc594b623959dce961dc52333cd46")
set(mpv_file "${CMAKE_BINARY_DIR}/${mpv_archive}")
set(mpv_dir "${mpv_file}.dir")
set(IPTV_LIBMPV_DLL "${mpv_dir}/libmpv-2.dll")

if(EXISTS "${IPTV_LIBMPV_DLL}")
  file(SHA256 "${IPTV_LIBMPV_DLL}" dll_hash)
  if(dll_hash STREQUAL mpv_dll_sha256)
    return()
  endif()
endif()

if(EXISTS "${mpv_file}")
  file(SHA256 "${mpv_file}" archive_hash)
endif()
if(NOT archive_hash STREQUAL mpv_sha256)
  # GitHub builds rotate. SourceForge also archives the weekly builds.
  foreach(mirror IN ITEMS
      "https://downloads.sourceforge.net/project/mpv-player-windows/libmpv"
      "https://github.com/shinchiro/mpv-winbuild-cmake/releases/download/20261108")
    message(STATUS "Downloading ${mpv_archive} from ${mirror}")
    file(DOWNLOAD "${mirror}/${mpv_archive}" "${mpv_file}"
         TLS_VERIFY ON TIMEOUT 120 STATUS result)
    file(SHA256 "${mpv_file}" archive_hash)
    if(archive_hash STREQUAL mpv_sha256)
      break()
    endif()
  endforeach()
  if(NOT archive_hash STREQUAL mpv_sha256)
    message(FATAL_ERROR "Could not verify ${mpv_archive} (${result}). Expected SHA256 ${mpv_sha256}.")
  endif()
endif()

file(MAKE_DIRECTORY "${mpv_dir}")
execute_process(COMMAND "${CMAKE_COMMAND}" -E tar xf "${mpv_file}" libmpv-2.dll
                WORKING_DIRECTORY "${mpv_dir}" RESULT_VARIABLE result)
if(NOT result EQUAL 0)
  message(FATAL_ERROR "Could not extract libmpv-2.dll from ${mpv_archive}")
endif()
file(SHA256 "${IPTV_LIBMPV_DLL}" dll_hash)
if(NOT dll_hash STREQUAL mpv_dll_sha256)
  message(FATAL_ERROR "Unexpected libmpv-2.dll hash after extracting ${mpv_archive}")
endif()

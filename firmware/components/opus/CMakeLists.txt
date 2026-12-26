idf_component_register(INCLUDE_DIRS "upstream/include")
set(OPUS_FIXED_POINT ON CACHE BOOL "" FORCE)
set(OPUS_FLOAT_API OFF CACHE BOOL "" FORCE)
# Diary owns the only firmware encoder. Opus scratch allocations use the heap,
# so encoding and filesystem writes can share the main task's internal stack.
set(OPUS_VAR_ARRAYS OFF CACHE BOOL "" FORCE)
set(OPUS_USE_ALLOCA OFF CACHE BOOL "" FORCE)
set(OPUS_NONTHREADSAFE_PSEUDOSTACK ON CACHE BOOL "" FORCE)
set(OPUS_BUILD_TESTING OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_PKG_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_CMAKE_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
add_subdirectory(upstream EXCLUDE_FROM_ALL)
target_link_libraries(${COMPONENT_LIB} INTERFACE opus)

file(GLOB fvad_sources "upstream/src/*.c" "upstream/src/signal_processing/*.c" "upstream/src/vad/*.c")
idf_component_register(SRCS ${fvad_sources} INCLUDE_DIRS "upstream/include")

--mm:orc
--threads:on
when defined(release):
  --exceptions:goto
  --panics:on
  --passC:"-ffunction-sections -fdata-sections"
  --passL:"-Wl,--gc-sections -s"

{ asix }:

# Harbor writes the synthesis and place and route scripts into the IP.
# Asix runs them against the PDK.
{
  ip,
  name ? "${ip.name}-asic",
  topCell,
  clockPeriodNs,
  ...
}@args:
let
  tapeout = asix.mkTapeout (
    args
    // {
      inherit
        ip
        name
        topCell
        clockPeriodNs
        ;
    }
  );
in
tapeout.overrideAttrs (prev: {
  passthru = (prev.passthru or { }) // {
    inherit ip;
    verify = asix.mkVerify { inherit tapeout; };
  };
})

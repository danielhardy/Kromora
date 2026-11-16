# RAW exposure and detail experiments

> Dated evidence from 4 November 2026, macOS 27.2. The crops and one-off scripts were removed from
> the repository. Current routing is [RAW exposure](../architecture/engineering.md#raw-exposure-routing)
> and [RAW noise reduction](../architecture/engineering.md#raw-noise-reduction-routing). The numbers
> agents should cite are in [Measured state](measurements.md).

The production decision that followed these experiments routes global RAW exposure and supported
luminance noise reduction through the decoder. The experiments themselves did not prove recovered
sensor highlights.

## Exposure

Full-resolution crops of two Sony ARWs compared decoder exposure at −2 EV with RGB exposure at −2 EV,
after one global gain matched the 800-pixel whole-image median (0.628 on DSC01153, 0.621 on DSC00324).

On the DSC01153 flag crop, RAW exposure had crop-wide linear luminance standard deviation 0.0620
versus 0.0244 for RGB and 0.0264 for RGB with EDR 1. Mean adjacent-pixel difference was 0.00171
versus 0.00096 and 0.00104. Mean crop luminance also differed (0.0325 vs 0.0247 and 0.0253), so the
result is a tone-response difference, not a demonstration of highlight recovery. RGB+EDR was closer
to RGB than to RAW.

An earlier 800-pixel pass on DSC00324 and DSC01153 showed the same kind of difference and was not a
full-resolution quality study. At equal EV the two supplemental DNG controls (IMG_0370, IMG_0797)
were equal-pixel. Isolated 800-pixel timings on DSC00324 (first construct about 140 ms, RAW exposure
ticks about 102–113 ms, RGB exposure on a materialized float about 0.9–7.8 ms) were a cold-filter
proxy, not `RenderEngine` interaction time. Those app-level numbers are in the measured-state note.

## Detail

On ISO 2000 DSC00324, Apple's decoder defaulted to luminance noise reduction 0.712 and sharpness
0.890. Changing either moved a 1140×1140 crop. That pass did not match noise or detail levels, so it
did not justify replacing the RGB controls. The later matched comparison is in the measured-state
note under RAW noise-reduction routing: decoder luminance kept most edge contrast without the RGB
filter's halos, colour noise reduction and sharpening stayed RGB, and the matched crop sheets were
removed with this tree.

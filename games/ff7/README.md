# FF7 Remake and Rebirth

For Final Fantasy VII Remake Intergrade and Final Fantasy VII Rebirth. Needs the Unreal plugin, which does the rest.

- Wraith's game speed goes through the game's own, its debug channel, since the games set Unreal's time dilation themselves each frame. 0 pauses the world, while the free camera and posing carry on.
- Photo mode's Look goes by the fields each game's renderer does, and hides the ones it ignores.
  - Remake: exposure, saturation, chromatic aberration, motion blur and depth of field work. Contrast, white balance, gamma, gain and sensor width are hidden.
  - Rebirth: vignette and depth of field work. Exposure, chromatic aberration and tint are hidden.

// The neon terminal booth (theme 1): rusted metal, CRT monitors, neon tubes, a wet street.
//
// Reflections in the wet street are the scene drawn a second time, mirrored in y = 0. The
// mirrored copies are shaded exactly like their originals: every material works in
// "shading space", where a mirrored fragment's position, normal and eye are flipped back.
// Included by mesh.frag (needs v_world, v_normal, v_uv, v_local, tex, sd_round_box).
//
// The booth's materials, in five modules (this one re-exports them for mesh.slang):
//   booth_lighting   shading space, bump mapping, the lights, fog, shade()
//   booth_materials  paint, rust, paper, metals, glass, the faceplate, bullet holes
//   booth_devices    the fronts of the devices
//   booth_screens    neon, emissive text, the CRTs' idle pictures
//   booth_street     the wet street, the buildings, the sky
__exported import booth_lighting;
__exported import booth_materials;
__exported import booth_devices;
__exported import booth_screens;
__exported import booth_street;

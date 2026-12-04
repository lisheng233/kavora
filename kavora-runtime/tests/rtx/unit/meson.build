#############################################################################
# Copyright (c) 2023-2026, NVIDIA CORPORATION. All rights reserved.
#
# Permission is hereby granted, free of charge, to any person obtaining a
# copy of this software and associated documentation files (the "Software"),
# to deal in the Software without restriction, including without limitation
# the rights to use, copy, modify, merge, publish, distribute, sublicense,
# and/or sell copies of the Software, and to permit persons to whom the
# Software is furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in
# all copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
# THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
# FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
# DEALINGS IN THE SOFTWARE.
#############################################################################

test_unit_deps = [ dxvk_deps, dxvk_extradep, util_dep, tracy_dep ]

test_env = environment({'MALLOC_PERTURB_': '0'})

# include remix deps on the search path
foreach external_dll : external_dll_paths
  test_env.append('PATH', external_dll)
endforeach

tests = []
exe = executable('fastop_minmax',  files('test_fastop_minmax.cpp'),  dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('fastop_minmax', exe, env: test_env)
tests += exe

exe = executable('fastop_copysubtract',  files('test_fastop_copysubtract.cpp'),  dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('fastop_copysubtract', exe, env: test_env)
tests += exe

exe = executable('fastop_parallelmemcpy',  files('test_fastop_parallelmemcpy.cpp'),  dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('fastop_parallelmemcpy', exe, env: test_env)
tests += exe

exe = executable('util_threadpool',  files('test_util_threadpool.cpp'),  dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('util_threadpool', exe, env: test_env, timeout: 60)
tests += exe

exe = executable('test_intersection_helper_sat',  files('test_intersection_helper_sat.cpp'), include_directories : test_include_path,  dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_intersection_helper_sat', exe, env: test_env)
tests += exe

exe = executable('test_remix_retained_scene', files('test_remix_retained_scene.cpp'), include_directories : remix_api_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_remix_retained_scene', exe, env: test_env)
tests += exe

exe = executable('test_pnext',  files('test_pnext.cpp'), include_directories : remix_api_include_path,  dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_pnext', exe, env: test_env)
tests += exe

exe = executable('test_spatial_map',  files('test_spatial_map.cpp'), include_directories : test_include_path,  dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_spatial_map', exe, env: test_env)
tests += exe

exe = executable('test_retained_buffer_table',  files('test_retained_buffer_table.cpp'), include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_retained_buffer_table', exe, env: test_env)
tests += exe

exe = executable('test_pending_slot_queues',  files('test_pending_slot_queues.cpp'), include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_pending_slot_queues', exe, env: test_env)
tests += exe

exe = executable('test_capture_termination_guard',  files('test_capture_termination_guard.cpp'), include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_capture_termination_guard', exe, env: test_env)
tests += exe

exe = executable('test_bindless_buffer_mirror',  files('test_bindless_buffer_mirror.cpp'), include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_bindless_buffer_mirror', exe, env: test_env)
tests += exe

exe = executable('test_spirv_resource_interface', files('test_spirv_resource_interface.cpp'), include_directories : dxvk_include_path, dependencies : test_unit_deps, link_with : spirv_lib, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_spirv_resource_interface', exe, env: test_env)
tests += exe

exe = executable('test_documentation',  files('test_documentation.cpp'), include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_documentation', exe, env: test_env, priority : -50, args: d3d9_dll.full_path())
tests += exe

exe = executable('test_graph_documentation',  files('test_graph_documentation.cpp'), include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_graph_documentation', exe, env: test_env, priority : -50, args: d3d9_dll.full_path())
tests += exe

exe = executable('test_remix_categories', files('test_remix_categories.cpp'), dependencies : usd_dep, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_remix_categories', exe, env: test_env, priority : -50, args: [ d3d9_dll.full_path(), remix_categories_plugin.full_path() ], depends: [ d3d9_dll, remix_categories_plugin ])
tests += exe

exe = executable('test_particle_system_schema', files('test_particle_system_schema.cpp'), dependencies : usd_dep, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_particle_system_schema', exe, env: test_env, args: remix_particle_system_plugin.full_path(), depends: remix_particle_system_plugin)
tests += exe

exe = executable('test_particle_drag', files('test_particle_drag.cpp'), include_directories : test_include_path, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_particle_drag', exe, env: test_env)
tests += exe

foreach test_name : ['test_particle_screen_size', 'test_water_particle_contracts']
  exe = executable(test_name, files(test_name + '.cpp'), include_directories : test_include_path,
    win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
  test(test_name, exe, env: test_env)
  tests += exe
endforeach

exe = executable('test_graph_usd_parser',  files('graph/test_component.h', 'graph/test_flexible_component.h', 'graph/test_flexible_component.cpp', 'test_graph_usd_parser.cpp'),
  include_directories : test_include_path, dependencies : [ test_unit_deps, d3d9_dep ], link_with: [ dxvk_lib ] , win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_graph_usd_parser', exe, env: test_env)
tests += exe

exe = executable('test_hot_reload', files('test_hot_reload.cpp'),
  include_directories : test_include_path, dependencies : [ test_unit_deps, d3d9_dep ], link_with: [ dxvk_lib ], win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_hot_reload', exe, env: test_env)
tests += exe

exe = executable('test_transform_components',  files('test_transform_components.cpp'), 
  include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], link_with: [ dxvk_lib ] , win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_transform_components', exe, env: test_env)
tests += exe

exe = executable('test_rtx_feature_options', files('test_rtx_feature_options.cpp'),
  include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], link_with: [ dxvk_lib ], win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_rtx_feature_options', exe, env: test_env)
tests += exe

exe = executable('test_rtx_option',  files('test_rtx_option.cpp'), 
  include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], link_with: [ dxvk_lib ] , win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_rtx_option', exe, env: test_env)
tests += exe

exe = executable('test_rtx_option_dynamic',  files('test_rtx_option_dynamic.cpp'),
  include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], link_with: [ d3d9_dll, dxvk_lib ] , win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_rtx_option_dynamic', exe, env: test_env)
tests += exe

exe = executable('test_remix_api_config', files('test_remix_api_config.cpp'),
  include_directories : [ test_include_path, remix_api_include_path ], dependencies : [ d3d9_dep, test_unit_deps ], link_with: [ d3d9_dll, dxvk_lib ], win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_remix_api_config', exe, env: test_env)
tests += exe

exe = executable('test_dome_blending', files('test_dome_blending.cpp'),
  include_directories : [ test_include_path, dxvk_shader_include_path ], dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_dome_blending', exe, env: test_env)
tests += exe

exe = executable('test_display_color', files('test_display_color.cpp'),
  include_directories : test_include_path, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_display_color', exe, env: test_env)
tests += exe

exe = executable('test_display_output', files('test_display_output.cpp', '../../../src/dxvk/dxvk_display_policy.cpp'),
  include_directories : test_include_path, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_display_output', exe, env: test_env)
tests += exe

exe = executable('test_option_layer_export',  files('test_option_layer_export.cpp'), 
  include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], link_with: [ dxvk_lib ] , win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_option_layer_export', exe, env: test_env)
tests += exe

exe = executable('test_preserved_object_picking',  files('test_preserved_object_picking.cpp'),
  include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], link_with: [ dxvk_lib ] , win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_preserved_object_picking', exe, env: test_env)
tests += exe

exe = executable('test_f16tof32',  files('test_f16tof32.cpp'),  include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_f16tof32', exe, env: test_env)
tests += exe

exe = executable('test_gpu_profile', files('test_gpu_profile.cpp'),
  include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], link_with: [ d3d9_dll, dxvk_lib ], win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_gpu_profile', exe, env: test_env)
tests += exe

exe = executable('test_gpu_crash_recorder', files('test_gpu_crash_recorder.cpp'),
  include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], link_with: [ dxvk_lib ], win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_gpu_crash_recorder', exe, env: test_env)
tests += exe

exe = executable('test_gpu_overrides', files('test_gpu_overrides.cpp'),
  include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], link_with: [ d3d9_dll, dxvk_lib ], win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_gpu_overrides', exe, env: test_env)
tests += exe

exe = executable('test_texture_transform', files('test_texture_transform.cpp'),
  include_directories : test_include_path, dependencies : [ d3d9_dep, test_unit_deps ], link_with: [ dxvk_lib ], win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_texture_transform', exe, env: test_env)
tests += exe

if dxvk_is_x64 and get_option('remix_with_shim')
  exe = executable('test_remix_shim', files('test_remix_shim.cpp'), include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
  test('test_remix_shim', exe, env: test_env, args: d3d9_shim_dll.full_path(), depends: [ d3d9_shim_dll, d3d9_impl_dll ])
  tests += exe
endif

exe = executable('test_remix_texture_data', files('test_remix_texture_data.cpp'),
  include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_remix_texture_data', exe, env: test_env)
tests += exe

exe = executable('test_remix_texture_updates', files('test_remix_texture_updates.cpp'),
  include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_remix_texture_updates', exe, env: test_env)
tests += exe

executable('texture_mip_fixtures', files('texture_mip_fixtures.cpp'),
  include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])

exe = executable('test_remix_texcoord_bounds', files('test_remix_texcoord_bounds.cpp'),
  include_directories : [test_include_path, dxvk_shader_include_path], dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_remix_texcoord_bounds', exe, env: test_env)
tests += exe

exe = executable('test_remix_com_ownership', files('test_remix_com_ownership.cpp'),
  include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_remix_com_ownership', exe, env: test_env)
tests += exe

exe = executable('test_remix_mesh_indices', files('test_remix_mesh_indices.cpp'),
  include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_remix_mesh_indices', exe, env: test_env)

tests += exe

exe = executable('test_remix_mesh_vertices', files('test_remix_mesh_vertices.cpp'),
  include_directories : remix_api_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_remix_mesh_vertices', exe, env: test_env)
tests += exe

exe = executable('test_height_fog', files('test_height_fog.cpp'),
  include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_height_fog', exe, env: test_env)
tests += exe

exe = executable('test_volume_transport', files('test_volume_transport.cpp'),
  include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_volume_transport', exe, env: test_env)
tests += exe

exe = executable('test_sparse_pixel_budget', files('test_sparse_pixel_budget.cpp'),
  include_directories : test_include_path, dependencies : test_unit_deps, win_subsystem : 'console', override_options: ['cpp_std='+dxvk_cpp_std])
test('test_sparse_pixel_budget', exe, env: test_env)
tests += exe

# Explicitly opt in to shader readback tests on a hardware or software Vulkan device.
run_target('test_display_color_gpu',
  command: [python_interpreter, files('test_display_color_gpu.py')])
run_target('test_display_present',
  command: [python_interpreter, files('test_display_present.py'), '--device', 'vulkan'])
run_target('test_dome_atmosphere',
  command: [python_interpreter, files('test_dome_atmosphere.py')])
run_target('test_air_transport',
  command: [python_interpreter, files('test_air_transport.py')])
run_target('test_volume_nrc',
  command: [python_interpreter, files('test_volume_nrc.py')])
run_target('test_bloom_transport',
  command: [python_interpreter, files('test_bloom_transport.py')])
run_target('test_cloud_transport',
  command: [python_interpreter, files('test_cloud_transport.py')])
run_target('test_cloud_lighting',
  command: [python_interpreter, files('test_cloud_lighting.py')])
run_target('test_cloud_direct_light',
  command: [python_interpreter, files('test_cloud_direct_light.py')])
run_target('test_cloud_scattering',
  command: [python_interpreter, files('test_cloud_scattering.py'), '--device', 'vulkan'])
foreach test_name : ['test_cloud_morphology', 'test_cloud_density_math',
                     'test_cloud_view_ranges', 'test_cloud_matrix_plan']
  run_target(test_name, command: [python_interpreter, files(test_name + '.py')])
endforeach
run_target('test_atmosphere_moments',
  command: [python_interpreter, files('test_atmosphere_moments.py')])
run_target('render_cloud_atmosphere',
  command: [python_interpreter, files('render_cloud_atmosphere.py'),
    '--output', meson.current_build_dir() / 'cloud-atmosphere'])
run_target('render_cloud_preview',
  command: [python_interpreter, files('render_cloud_preview.py'),
    '--output', meson.current_build_dir() / 'cloud-preview'])

alias_target('unit_tests', tests)

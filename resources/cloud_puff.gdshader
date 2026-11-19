shader_type spatial;
render_mode cull_back, depth_draw_opaque;

// 低多边形 3D 云朵：底部偏蓝灰、顶部偏白，不参与光照计算，
// 避免云层被方向光打出硬阴影，远看更接近柔软的体积云。
uniform vec4 cloud_top : source_color = vec4(0.98, 0.99, 1.0, 1.0);
uniform vec4 cloud_bottom : source_color = vec4(0.62, 0.70, 0.82, 1.0);

varying float v_height;

void vertex() {
	v_height = clamp(VERTEX.y * 0.5 + 0.5, 0.0, 1.0);
}

void fragment() {
	vec3 c = mix(cloud_bottom.rgb, cloud_top.rgb, v_height);
	ALBEDO = c;
	EMISSION = c * 0.12;
	ROUGHNESS = 1.0;
	METALLIC = 0.0;
	ALPHA = 1.0;
}

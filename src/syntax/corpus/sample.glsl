#version 450 core

// A small terrain shader, written for the syntax corpus.
#define MAX_LIGHTS 8
#define PI 3.14159265
#define SCALE(x) ((x) * 2.0)

#ifdef USE_FOG
#define FOG_ENABLED 1
#else
#define FOG_ENABLED 0
#endif

layout(location = 0) in vec3 a_position;
layout(location = 1) in vec3 a_normal;
layout(location = 2) in vec2 a_uv;

layout(location = 0) out vec2 v_uv;
layout(location = 1) out vec3 v_normal;
layout(location = 2) out vec3 v_world;

uniform mat4 u_model;
uniform mat4 u_view_projection;
uniform vec3 u_camera;
uniform float u_time;
uniform sampler2D u_albedo;

struct Light {
    vec3 position;
    vec3 colour;
    float intensity;
};

uniform Light u_lights[MAX_LIGHTS];
uniform int u_light_count;

const float EPSILON = 1e-4;
const vec3 AMBIENT = vec3(0.05, 0.06, 0.08);

float saturate(float value) {
    return clamp(value, 0.0, 1.0);
}

vec3 shade(Light light, vec3 normal, vec3 world_pos) {
    vec3 to_light = normalize(light.position - world_pos);
    float diffuse = max(dot(normal, to_light), 0.0);
    float distance = length(light.position - world_pos);
    float attenuation = light.intensity / (1.0 + distance * distance);
    return light.colour * diffuse * attenuation;
}

void main() {
    vec4 world = u_model * vec4(a_position, 1.0);
    vec3 normal = normalize(mat3(u_model) * a_normal);

    v_uv = a_uv;
    v_normal = normal;
    v_world = world.xyz;

    vec3 colour = AMBIENT;
    for (int i = 0; i < MAX_LIGHTS; ++i) {
        if (i >= u_light_count) {
            break;
        }
        Light light = u_lights[i];
        colour += shade(light, normal, world.xyz);
    }

    if (u_time > 0.0 && FOG_ENABLED == 1) {
        float fog = saturate(1.0 - exp(-u_time * 0.1));
        colour = mix(colour, vec3(0.7), fog);
    }

    gl_Position = u_view_projection * world;
    v_uv = SCALE(v_uv);
}

// A second entry point, for the source colouring.
vec3 tonemap(vec3 hdr) {
    vec3 mapped = hdr / (hdr + vec3(1.0));
    return pow(mapped, vec3(1.0 / 2.2));
}

/*
 * Fragment-side helpers, kept here only to exercise comments.
 */
float luminance(vec3 colour) {
    return dot(colour, vec3(0.2126, 0.7152, 0.0722));
}

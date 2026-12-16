#define GL_GLEXT_PROTOTYPES
#include <EGL/egl.h>
#include <GL/glcorearb.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "Failed: %s\n", #expr); return 1; } } while (0)

int main(void)
{
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    CHECK(eglInitialize(d, NULL, NULL) && eglBindAPI(EGL_OPENGL_API));
    const EGLint attrs[] = {EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT, EGL_SURFACE_TYPE, 0, EGL_NONE};
    EGLConfig config;
    EGLint n;
    CHECK(eglChooseConfig(d, attrs, &config, 1, &n) && n);
    const EGLint version[] = {EGL_CONTEXT_MAJOR_VERSION, 4, EGL_CONTEXT_MINOR_VERSION, 3, EGL_NONE};
    EGLContext ctx = eglCreateContext(d, config, EGL_NO_CONTEXT, version);
    CHECK(ctx != EGL_NO_CONTEXT && eglMakeCurrent(d, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx));
    const char *renderer = (const char *)glGetString(GL_RENDERER);
    puts(renderer);
    CHECK(strstr(renderer, "zink"));

    const char *source =
        "#version 430\n"
        "layout(local_size_x=1) in;"
        "layout(binding=0) uniform sampler2D f;"
        "layout(binding=1) uniform usampler2D u;"
        "layout(std430,binding=0) buffer Output { uvec4 result[4]; };"
        "void main() {"
        "  result[0]=floatBitsToUint(textureLod(f,vec2(-1,0.5),0));"
        "  result[1]=floatBitsToUint(textureLod(f,vec2(0,0.5),0));"
        "  result[2]=floatBitsToUint(textureLod(f,vec2(0.5),0));"
        "  result[3]=textureLod(u,vec2(0.5,2),0);"
        "}";
    GLuint program = glCreateShaderProgramv(GL_COMPUTE_SHADER, 1, &source);
    GLint linked;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    CHECK(linked);
    glUseProgram(program);
    GLuint tex[2], out;
    glGenTextures(2, tex);
    const GLfloat center[] = {1, 0, 0.25f, 0.5f};
    const GLfloat border[] = {0.25f, 0.5f, 0.75f, 1};
    const GLfloat edge[] = {0.625f, 0.25f, 0.5f, 0.75f};
    const GLuint integer[] = {7, 57, 513, 27};
    for (unsigned i = 0; i < 2; i++) {
        glActiveTexture(GL_TEXTURE0 + i);
        glBindTexture(GL_TEXTURE_2D, tex[i]);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_BORDER);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_BORDER);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, i ? GL_NEAREST : GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, i ? GL_NEAREST : GL_LINEAR);
        if (i) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA32UI, 1, 1, 0, GL_RGBA_INTEGER, GL_UNSIGNED_INT,
                         (GLuint[]){1, 2, 3, 4});
            glTexParameterIuiv(GL_TEXTURE_2D, GL_TEXTURE_BORDER_COLOR, integer);
        } else {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA32F, 1, 1, 0, GL_RGBA, GL_FLOAT, center);
            glTexParameterfv(GL_TEXTURE_2D, GL_TEXTURE_BORDER_COLOR, border);
        }
    }
    uint32_t result[4][4];
    glGenBuffers(1, &out);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, out);
    glBufferData(GL_SHADER_STORAGE_BUFFER, sizeof(result), NULL, GL_DYNAMIC_READ);
    glDispatchCompute(1, 1, 1);
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
    glGetBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, sizeof(result), result);
    CHECK(glGetError() == GL_NO_ERROR);
    CHECK(!memcmp(result[0], border, sizeof(border)));
    CHECK(!memcmp(result[1], edge, sizeof(edge)));
    CHECK(!memcmp(result[2], center, sizeof(center)));
    CHECK(!memcmp(result[3], integer, sizeof(integer)));
    eglMakeCurrent(d, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroyContext(d, ctx);
    eglTerminate(d);
    puts("Zink custom border colours passed");
}

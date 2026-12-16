#include <EGL/egl.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "Failed: %s\n", #expr); exit(1); } } while (0)

static void attach(GLuint program, GLenum stage, const char *source)
{
    GLuint shader = glCreateShader(stage);
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    GLint compiled;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
    CHECK(compiled);
    glAttachShader(program, shader);
    glDeleteShader(shader);
}

int main(void)
{
    EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    CHECK(eglInitialize(display, NULL, NULL));
    EGLConfig config;
    EGLint count;
    const EGLint attrs[] = {EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT, EGL_SURFACE_TYPE, 0, EGL_NONE};
    CHECK(eglChooseConfig(display, attrs, &config, 1, &count) && count);
    const EGLint version[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
    EGLContext context = eglCreateContext(display, config, EGL_NO_CONTEXT, version);
    CHECK(context != EGL_NO_CONTEXT);
    CHECK(eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, context));
    const char *renderer = (const char *)glGetString(GL_RENDERER);
    puts(renderer);
    CHECK(strstr(renderer, "zink"));
    CHECK(strstr((const char *)glGetString(GL_EXTENSIONS), "GL_EXT_multisampled_render_to_texture"));
    PFNGLFRAMEBUFFERTEXTURE2DMULTISAMPLEEXTPROC attach_msaa =
        (PFNGLFRAMEBUFFERTEXTURE2DMULTISAMPLEEXTPROC)eglGetProcAddress("glFramebufferTexture2DMultisampleEXT");
    CHECK(attach_msaa);

    GLuint program = glCreateProgram();
    attach(program, GL_VERTEX_SHADER, "#version 300 es\nout float id;\n"
           "void main() { id = float(gl_VertexID); gl_Position = vec4(0,0,0,1); gl_PointSize = 1.; }");
    attach(program, GL_FRAGMENT_SHADER, "#version 300 es\nout highp vec4 color;\n"
           "void main() { color = vec4(0); }");
    glTransformFeedbackVaryings(program, 1, (const char *[]){"id"}, GL_SEPARATE_ATTRIBS);
    glLinkProgram(program);
    glUseProgram(program);

    GLuint texture, fb, buffer, query;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    const GLubyte pixels[16 * 16 * 4] = {1};
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 16, 16, 0, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    glGenFramebuffers(1, &fb);
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
    attach_msaa(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0, 4);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    glViewport(0, 0, 16, 16);

    const GLfloat expected[] = {1, 2, 3, 6, 7};
    glGenBuffers(1, &buffer);
    glBindBufferBase(GL_TRANSFORM_FEEDBACK_BUFFER, 0, buffer);
    glBufferData(GL_TRANSFORM_FEEDBACK_BUFFER, sizeof(expected), NULL, GL_DYNAMIC_READ);
    glGenQueries(1, &query);
    glEnable(GL_RASTERIZER_DISCARD);
    CHECK(glGetError() == GL_NO_ERROR);
    glBeginQuery(GL_TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN, query);
    glBeginTransformFeedback(GL_POINTS);
    glDrawArrays(GL_POINTS, 1, 3);
    glPauseTransformFeedback();
    glDrawArrays(GL_POINTS, 10, 1);
    glResumeTransformFeedback();
    glDrawArrays(GL_POINTS, 6, 2);
    glEndTransformFeedback();
    glEndQuery(GL_TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN);
    CHECK(glGetError() == GL_NO_ERROR);

    const void *data = glMapBufferRange(GL_TRANSFORM_FEEDBACK_BUFFER, 0, sizeof(expected), GL_MAP_READ_BIT);
    CHECK(data && !memcmp(data, expected, sizeof(expected)));
    CHECK(glUnmapBuffer(GL_TRANSFORM_FEEDBACK_BUFFER));
    GLuint written;
    glGetQueryObjectuiv(query, GL_QUERY_RESULT, &written);
    CHECK(glGetError() == GL_NO_ERROR);
    printf("Captured five points, query reported %u\n", written);
    CHECK(written == 5);
    eglTerminate(display);
    return 0;
}

#pragma once

// A inclure uniquement dans VideoEngine.cpp apres GLFW pour charger OpenGL 3.3 Core
// sans conflit de macros avec imgui_impl_opengl3_loader.h.

#include <GLFW/glfw3.h>

#include <cstddef>

namespace gl33 {

using GLchar = char;
using GLsizeiptr = std::ptrdiff_t;

constexpr GLenum kClampToEdge = 0x812F;
constexpr GLenum kTexture0 = 0x84C0;
constexpr GLenum kArrayBuffer = 0x8892;
constexpr GLenum kStaticDraw = 0x88E4;
constexpr GLenum kFragmentShader = 0x8B30;
constexpr GLenum kVertexShader = 0x8B31;
constexpr GLenum kCompileStatus = 0x8B81;
constexpr GLenum kLinkStatus = 0x8B82;
constexpr GLenum kFramebuffer = 0x8D40;
constexpr GLenum kColorAttachment0 = 0x8CE0;
constexpr GLenum kFramebufferComplete = 0x8CD5;

struct Functions {
    GLuint(APIENTRY* CreateShader)(GLenum type) = nullptr;
    void(APIENTRY* ShaderSource)(GLuint shader, GLsizei count, const GLchar* const* string, const GLint* length) = nullptr;
    void(APIENTRY* CompileShader)(GLuint shader) = nullptr;
    void(APIENTRY* GetShaderiv)(GLuint shader, GLenum pname, GLint* params) = nullptr;
    void(APIENTRY* GetShaderInfoLog)(GLuint shader, GLsizei maxLength, GLsizei* length, GLchar* infoLog) = nullptr;
    void(APIENTRY* DeleteShader)(GLuint shader) = nullptr;

    GLuint(APIENTRY* CreateProgram)() = nullptr;
    void(APIENTRY* AttachShader)(GLuint program, GLuint shader) = nullptr;
    void(APIENTRY* LinkProgram)(GLuint program) = nullptr;
    void(APIENTRY* GetProgramiv)(GLuint program, GLenum pname, GLint* params) = nullptr;
    void(APIENTRY* GetProgramInfoLog)(GLuint program, GLsizei maxLength, GLsizei* length, GLchar* infoLog) = nullptr;
    void(APIENTRY* DeleteProgram)(GLuint program) = nullptr;
    void(APIENTRY* UseProgram)(GLuint program) = nullptr;

    GLint(APIENTRY* GetUniformLocation)(GLuint program, const GLchar* name) = nullptr;
    void(APIENTRY* Uniform1i)(GLint location, GLint v0) = nullptr;
    void(APIENTRY* Uniform1f)(GLint location, GLfloat v0) = nullptr;
    void(APIENTRY* Uniform2f)(GLint location, GLfloat v0, GLfloat v1) = nullptr;

    void(APIENTRY* GenVertexArrays)(GLsizei n, GLuint* arrays) = nullptr;
    void(APIENTRY* BindVertexArray)(GLuint array) = nullptr;
    void(APIENTRY* DeleteVertexArrays)(GLsizei n, const GLuint* arrays) = nullptr;

    void(APIENTRY* GenBuffers)(GLsizei n, GLuint* buffers) = nullptr;
    void(APIENTRY* BindBuffer)(GLenum target, GLuint buffer) = nullptr;
    void(APIENTRY* BufferData)(GLenum target, GLsizeiptr size, const void* data, GLenum usage) = nullptr;
    void(APIENTRY* DeleteBuffers)(GLsizei n, const GLuint* buffers) = nullptr;

    void(APIENTRY* EnableVertexAttribArray)(GLuint index) = nullptr;
    void(APIENTRY* VertexAttribPointer)(GLuint index, GLint size, GLenum type, GLboolean normalized, GLsizei stride, const void* pointer) = nullptr;

    void(APIENTRY* ActiveTexture)(GLenum texture) = nullptr;

    void(APIENTRY* GenFramebuffers)(GLsizei n, GLuint* framebuffers) = nullptr;
    void(APIENTRY* BindFramebuffer)(GLenum target, GLuint framebuffer) = nullptr;
    void(APIENTRY* FramebufferTexture2D)(GLenum target, GLenum attachment, GLenum textarget, GLuint texture, GLint level) = nullptr;
    GLenum(APIENTRY* CheckFramebufferStatus)(GLenum target) = nullptr;
    void(APIENTRY* DeleteFramebuffers)(GLsizei n, const GLuint* framebuffers) = nullptr;

    bool load() noexcept {
        auto loadProc = [](auto& fnPtr, const char* name) -> bool {
            fnPtr = reinterpret_cast<std::remove_reference_t<decltype(fnPtr)>>(glfwGetProcAddress(name));
            return fnPtr != nullptr;
        };

        return loadProc(CreateShader, "glCreateShader") &&
               loadProc(ShaderSource, "glShaderSource") &&
               loadProc(CompileShader, "glCompileShader") &&
               loadProc(GetShaderiv, "glGetShaderiv") &&
               loadProc(GetShaderInfoLog, "glGetShaderInfoLog") &&
               loadProc(DeleteShader, "glDeleteShader") &&
               loadProc(CreateProgram, "glCreateProgram") &&
               loadProc(AttachShader, "glAttachShader") &&
               loadProc(LinkProgram, "glLinkProgram") &&
               loadProc(GetProgramiv, "glGetProgramiv") &&
               loadProc(GetProgramInfoLog, "glGetProgramInfoLog") &&
               loadProc(DeleteProgram, "glDeleteProgram") &&
               loadProc(UseProgram, "glUseProgram") &&
               loadProc(GetUniformLocation, "glGetUniformLocation") &&
               loadProc(Uniform1i, "glUniform1i") &&
               loadProc(Uniform1f, "glUniform1f") &&
               loadProc(Uniform2f, "glUniform2f") &&
               loadProc(GenVertexArrays, "glGenVertexArrays") &&
               loadProc(BindVertexArray, "glBindVertexArray") &&
               loadProc(DeleteVertexArrays, "glDeleteVertexArrays") &&
               loadProc(GenBuffers, "glGenBuffers") &&
               loadProc(BindBuffer, "glBindBuffer") &&
               loadProc(BufferData, "glBufferData") &&
               loadProc(DeleteBuffers, "glDeleteBuffers") &&
               loadProc(EnableVertexAttribArray, "glEnableVertexAttribArray") &&
               loadProc(VertexAttribPointer, "glVertexAttribPointer") &&
               loadProc(ActiveTexture, "glActiveTexture") &&
               loadProc(GenFramebuffers, "glGenFramebuffers") &&
               loadProc(BindFramebuffer, "glBindFramebuffer") &&
               loadProc(FramebufferTexture2D, "glFramebufferTexture2D") &&
               loadProc(CheckFramebufferStatus, "glCheckFramebufferStatus") &&
               loadProc(DeleteFramebuffers, "glDeleteFramebuffers");
    }
};

} // namespace gl33

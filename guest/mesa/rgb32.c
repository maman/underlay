#define GL_GLEXT_PROTOTYPES
#include <EGL/egl.h>
#include <GL/glcorearb.h>
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "rgb32-spv.h"

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "Failed: %s\n", #expr); exit(1); } } while (0)
#define VK(call) CHECK((call) == VK_SUCCESS)

enum { OFFSET = 4096, WORDS = 28 };
static const uint32_t input[] = {7, 11, 13, 0xc0200000, 0x3f000000, 0x41000000, 17, 19, 23};
static const unsigned ranges[] = {24, 36, 12, 32};
enum { SIZE = sizeof(input) };

static void verify(const uint32_t *words, size_t count, uint32_t last, int swapped)
{
    const uint32_t expected[WORDS] = {
        2, 3, swapped ? 2 : 1, swapped ? 1 : 2,
        0xc0200000, 0x3f000000, last, 0x3f800000,
        0xc0200000, 0x3f000000, last, 1,
        7, 11, 13, 1,
        0x3f000000, last, 17, 19,
        0, 0, 0, 1, 0, 0, 0, 1,
    };
    for (size_t i = 0; i < count; i++) {
        size_t j = swapped && i >= 12 && i < 20 ? (i < 16 ? i + 4 : i - 4) : i;
        if (words[i] != expected[j]) {
            fprintf(stderr, "result %zu component %zu: got %08x, expected %08x\n",
                    i / 4, i % 4, words[i], expected[j]);
            exit(1);
        }
    }
}

static GLuint stage(GLenum type, const char *source)
{
    GLuint program = glCreateShaderProgramv(type, 1, &source);
    GLint linked;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) {
        char log[4096];
        glGetProgramInfoLog(program, sizeof(log), NULL, log);
        fprintf(stderr, "%s\n", log);
        exit(1);
    }
    return program;
}

static void draw(void)
{
    GLuint vs = stage(GL_VERTEX_SHADER,
        "#version 430\n"
        "layout(binding=1) uniform isamplerBuffer src;"
        "layout(location=0) flat out uvec2 pair;"
        "void main() { gl_Position=vec4(0,0,0,1); pair=uvec2(texelFetch(src,2).xz); }");
    GLuint fs = stage(GL_FRAGMENT_SHADER,
        "#version 430\n"
        "layout(binding=3) uniform usamplerBuffer src;"
        "layout(location=0) flat in uvec2 pair;"
        "layout(location=0) out uvec4 pixel;"
        "void main() { pixel=uvec4(pair, texelFetch(src,0).yw); }");
    GLuint pipeline, vao, fbo, color;
    glUseProgram(0);
    glGenProgramPipelines(1, &pipeline);
    glBindProgramPipeline(pipeline);
    glUseProgramStages(pipeline, GL_VERTEX_SHADER_BIT, vs);
    glUseProgramStages(pipeline, GL_FRAGMENT_SHADER_BIT, fs);
    glGenVertexArrays(1, &vao);
    glBindVertexArray(vao);
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glGenRenderbuffers(1, &color);
    glBindRenderbuffer(GL_RENDERBUFFER, color);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA32UI, 1, 1);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, color);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    glViewport(0, 0, 1, 1);
    glDrawArrays(GL_POINTS, 0, 1);
    uint32_t pixel[4];
    glReadPixels(0, 0, 1, 1, GL_RGBA_INTEGER, GL_UNSIGNED_INT, pixel);
    CHECK(glGetError() == GL_NO_ERROR);
    CHECK(pixel[0] == 17 && pixel[1] == 23 && pixel[2] == 11 && pixel[3] == 1);
}

static void opengl(const char *venus_device)
{
    EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    CHECK(eglInitialize(display, NULL, NULL) && eglBindAPI(EGL_OPENGL_API));
    const EGLint attrs[] = {EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT, EGL_SURFACE_TYPE, 0, EGL_NONE};
    EGLConfig config;
    EGLint count;
    CHECK(eglChooseConfig(display, attrs, &config, 1, &count) && count);
    const EGLint version[] = {EGL_CONTEXT_MAJOR_VERSION, 4, EGL_CONTEXT_MINOR_VERSION, 3, EGL_NONE};
    EGLContext ctx = eglCreateContext(display, config, EGL_NO_CONTEXT, version);
    CHECK(ctx != EGL_NO_CONTEXT && eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx));
    const char *renderer = (const char *)glGetString(GL_RENDERER);
    puts(renderer);
    CHECK(strstr(renderer, "zink"));
    if (venus_device)
        CHECK(strstr(renderer, "MESA_KOSMICKRISP") && strstr(renderer, venus_device));

    FILE *file = fopen("rgb32.comp", "r");
    CHECK(file);
    char source[4096] = {0};
    CHECK(fread(source, 1, sizeof(source), file) > 0 && feof(file));
    fclose(file);
    glUseProgram(stage(GL_COMPUTE_SHADER, source));
    GLuint buffers[2], textures[4];
    glGenBuffers(2, buffers);
    glBindBuffer(GL_TEXTURE_BUFFER, buffers[0]);
    glBufferData(GL_TEXTURE_BUFFER, OFFSET + SIZE, NULL, GL_DYNAMIC_DRAW);
    glGenTextures(4, textures);
    const GLenum formats[] = {GL_RGB32F, GL_RGB32I, GL_RGB32UI, GL_RGBA32UI};
    for (int i = 0; i < 4; i++) {
        glActiveTexture(GL_TEXTURE0 + i);
        glBindTexture(GL_TEXTURE_BUFFER, textures[i]);
        glTexBufferRange(GL_TEXTURE_BUFFER, formats[i], buffers[0], OFFSET, ranges[i]);
        CHECK(glGetError() == GL_NO_ERROR);
    }
    glBufferSubData(GL_TEXTURE_BUFFER, OFFSET, SIZE, input);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 3, buffers[1]);
    uint32_t result[20];
    glBufferData(GL_SHADER_STORAGE_BUFFER, sizeof(result), NULL, GL_DYNAMIC_READ);
    for (unsigned i = 0; i < 3; i++) {
        uint32_t last = input[5] + i;
        if (i == 2) {
            glActiveTexture(GL_TEXTURE2);
            glBindTexture(GL_TEXTURE_BUFFER, textures[3]);
            glActiveTexture(GL_TEXTURE3);
            glBindTexture(GL_TEXTURE_BUFFER, textures[2]);
        }
        glBufferSubData(GL_TEXTURE_BUFFER, OFFSET + 20, sizeof(last), &last);
        glDispatchCompute(2, 1, 1);
        glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
        glGetBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, sizeof(result), result);
        CHECK(glGetError() == GL_NO_ERROR);
        verify(result, 20, last, i == 2);
    }
    draw();
    eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroyContext(display, ctx);
    eglTerminate(display);
}

static int underlay_device(VkPhysicalDevice gpu)
{
    VkPhysicalDeviceDriverProperties driver = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES};
    VkPhysicalDeviceProperties2 props = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &driver};
    vkGetPhysicalDeviceProperties2(gpu, &props);
    if (driver.driverID != VK_DRIVER_ID_MESA_VENUS) return 0;

    VkPhysicalDeviceDriverProperties host = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES};
    VkPhysicalDeviceLayeredApiVulkanPropertiesKHR vk = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_LAYERED_API_VULKAN_PROPERTIES_KHR,
        .properties = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &host}};
    VkPhysicalDeviceLayeredApiPropertiesKHR layer = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_LAYERED_API_PROPERTIES_KHR, .pNext = &vk};
    VkPhysicalDeviceLayeredApiPropertiesListKHR list = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_LAYERED_API_PROPERTIES_LIST_KHR,
        .layeredApiCount = 1, .pLayeredApis = &layer};
    props.pNext = &list;
    vkGetPhysicalDeviceProperties2(gpu, &props);
    return list.layeredApiCount && layer.layeredAPI == VK_PHYSICAL_DEVICE_LAYERED_API_VULKAN_KHR &&
           strcmp(host.driverName, "KosmicKrisp") == 0;
}

static void vulkan(char *venus_device)
{
    VkInstance instance;
    VK(vkCreateInstance(&(VkInstanceCreateInfo){.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &(VkApplicationInfo){.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
            .apiVersion = VK_API_VERSION_1_2}}, NULL, &instance));
    uint32_t n;
    VK(vkEnumeratePhysicalDevices(instance, &n, NULL));
    CHECK(n);
    VkPhysicalDevice devices[n];
    VK(vkEnumeratePhysicalDevices(instance, &n, devices));
    unsigned index = 0;
    if (venus_device) {
        while (index < n && !underlay_device(devices[index])) index++;
        if (index == n) {
            fprintf(stderr, "No Venus device backed by KosmicKrisp found.\n");
            exit(1);
        }
    }
    VkPhysicalDevice gpu = devices[index];
    VkPhysicalDeviceProperties props;
    vkGetPhysicalDeviceProperties(gpu, &props);
    puts(props.deviceName);
    if (venus_device) strcpy(venus_device, props.deviceName);
    const VkFormat formats[] = {VK_FORMAT_R32G32B32_SFLOAT, VK_FORMAT_R32G32B32_SINT,
                                VK_FORMAT_R32G32B32_UINT, VK_FORMAT_R32G32B32A32_UINT};
    for (unsigned i = 0; i < 4; i++) {
        VkFormatProperties fp;
        vkGetPhysicalDeviceFormatProperties(gpu, formats[i], &fp);
        CHECK(fp.bufferFeatures & VK_FORMAT_FEATURE_UNIFORM_TEXEL_BUFFER_BIT);
    }
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &n, NULL);
    VkQueueFamilyProperties families[n];
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &n, families);
    uint32_t q = 0;
    while (q < n && !(families[q].queueFlags & VK_QUEUE_COMPUTE_BIT)) q++;
    CHECK(q < n);
    VkDevice device;
    VK(vkCreateDevice(gpu, &(VkDeviceCreateInfo){.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1, .pQueueCreateInfos = &(VkDeviceQueueCreateInfo){
            .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueFamilyIndex = q,
            .queueCount = 1, .pQueuePriorities = &(float){1}},
        .enabledExtensionCount = 1, .ppEnabledExtensionNames = (const char *[]){VK_EXT_ROBUSTNESS_2_EXTENSION_NAME},
        .pEnabledFeatures = &(VkPhysicalDeviceFeatures){.robustBufferAccess = VK_TRUE},
        .pNext = &(VkPhysicalDeviceRobustness2FeaturesEXT){
            .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ROBUSTNESS_2_FEATURES_EXT,
            .robustBufferAccess2 = VK_TRUE,
            .pNext = &(VkPhysicalDeviceDescriptorIndexingFeatures){
                .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_FEATURES,
                .shaderUniformTexelBufferArrayDynamicIndexing = VK_TRUE,
                .shaderUniformTexelBufferArrayNonUniformIndexing = VK_TRUE}}}, NULL, &device));
    VkQueue queue;
    vkGetDeviceQueue(device, q, 0, &queue);
    VkBuffer buffer;
    VK(vkCreateBuffer(device, &(VkBufferCreateInfo){.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = OFFSET + SIZE, .usage = VK_BUFFER_USAGE_UNIFORM_TEXEL_BUFFER_BIT |
                                       VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT}, NULL, &buffer));
    VkMemoryRequirements req;
    vkGetBufferMemoryRequirements(device, buffer, &req);
    VkPhysicalDeviceMemoryProperties memory;
    vkGetPhysicalDeviceMemoryProperties(gpu, &memory);
    uint32_t type = 0;
    const VkMemoryPropertyFlags host = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    for (; type < memory.memoryTypeCount; type++)
        if ((req.memoryTypeBits & (1u << type)) && (memory.memoryTypes[type].propertyFlags & host) == host) break;
    CHECK(type < memory.memoryTypeCount);
    VkDeviceMemory allocation;
    VK(vkAllocateMemory(device, &(VkMemoryAllocateInfo){.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = req.size, .memoryTypeIndex = type}, NULL, &allocation));
    VK(vkBindBufferMemory(device, buffer, allocation, 0));
    void *data;
    VK(vkMapMemory(device, allocation, 0, VK_WHOLE_SIZE, 0, &data));
    VkBufferView views[4];
    VkDescriptorSetLayoutBinding bindings[4];
    for (unsigned i = 0; i < 4; i++) {
        VK(vkCreateBufferView(device, &(VkBufferViewCreateInfo){.sType = VK_STRUCTURE_TYPE_BUFFER_VIEW_CREATE_INFO,
            .buffer = buffer, .format = formats[i], .offset = OFFSET, .range = ranges[i]}, NULL, &views[i]));
        bindings[i] = (VkDescriptorSetLayoutBinding){i, i == 3 ? VK_DESCRIPTOR_TYPE_STORAGE_BUFFER :
            VK_DESCRIPTOR_TYPE_UNIFORM_TEXEL_BUFFER, i == 2 ? 2 : 1, VK_SHADER_STAGE_COMPUTE_BIT, NULL};
    }
    VkDescriptorSetLayout layout;
    VK(vkCreateDescriptorSetLayout(device, &(VkDescriptorSetLayoutCreateInfo){
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 4, .pBindings = bindings}, NULL, &layout));
    VkDescriptorPool pool;
    VK(vkCreateDescriptorPool(device, &(VkDescriptorPoolCreateInfo){.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
        .maxSets = 1, .poolSizeCount = 2, .pPoolSizes = (VkDescriptorPoolSize[]){
            {VK_DESCRIPTOR_TYPE_UNIFORM_TEXEL_BUFFER, 4}, {VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1}}}, NULL, &pool));
    VkDescriptorSet set;
    VK(vkAllocateDescriptorSets(device, &(VkDescriptorSetAllocateInfo){.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
        .descriptorPool = pool, .descriptorSetCount = 1, .pSetLayouts = &layout}, &set));
    VkDescriptorBufferInfo output = {buffer, 0, WORDS * 4};
    for (unsigned i = 0; i < 4; i++)
        vkUpdateDescriptorSets(device, 1, &(VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = set, .dstBinding = i, .descriptorCount = bindings[i].descriptorCount,
            .descriptorType = bindings[i].descriptorType, .pTexelBufferView = &views[i], .pBufferInfo = &output}, 0, NULL);
    VkPipelineLayout pl;
    VK(vkCreatePipelineLayout(device, &(VkPipelineLayoutCreateInfo){.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        .setLayoutCount = 1, .pSetLayouts = &layout}, NULL, &pl));
    VkShaderModule shader;
    VK(vkCreateShaderModule(device, &(VkShaderModuleCreateInfo){.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        .codeSize = sizeof(rgb32), .pCode = rgb32}, NULL, &shader));
    VkPipeline pipeline;
    VK(vkCreateComputePipelines(device, VK_NULL_HANDLE, 1, &(VkComputePipelineCreateInfo){
        .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, .layout = pl,
        .stage = {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                  .stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = shader, .pName = "main"}}, NULL, &pipeline));
    VkCommandPool commands;
    VK(vkCreateCommandPool(device, &(VkCommandPoolCreateInfo){.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .queueFamilyIndex = q}, NULL, &commands));
    VkCommandBuffer cmd;
    VK(vkAllocateCommandBuffers(device, &(VkCommandBufferAllocateInfo){.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = commands, .commandBufferCount = 1}, &cmd));
    memcpy((char *)data + OFFSET, input, SIZE);
    for (unsigned i = 0; i < 3; i++) {
        uint32_t last = input[5] + i;
        if (i == 2) {
            vkUpdateDescriptorSets(device, 1, &(VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                .dstSet = set, .dstBinding = 2, .descriptorCount = 2,
                .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_TEXEL_BUFFER,
                .pTexelBufferView = (VkBufferView[]){views[3], views[2]}}, 0, NULL);
        }
        VK(vkResetCommandPool(device, commands, 0));
        VK(vkBeginCommandBuffer(cmd, &(VkCommandBufferBeginInfo){.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO}));
        vkCmdFillBuffer(cmd, buffer, OFFSET + 20, 4, last);
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, 0, 1,
            &(VkMemoryBarrier){.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
                               .dstAccessMask = VK_ACCESS_SHADER_READ_BIT}, 0, NULL, 0, NULL);
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
        vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &set, 0, NULL);
        vkCmdDispatch(cmd, 1, 1, 1);
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1,
            &(VkMemoryBarrier){.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT,
                               .dstAccessMask = VK_ACCESS_HOST_READ_BIT}, 0, NULL, 0, NULL);
        VK(vkEndCommandBuffer(cmd));
        VK(vkQueueSubmit(queue, 1, &(VkSubmitInfo){.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .commandBufferCount = 1, .pCommandBuffers = &cmd}, VK_NULL_HANDLE));
        VK(vkQueueWaitIdle(queue));
        verify(data, WORDS, last, i == 2);
    }
    vkDestroyCommandPool(device, commands, NULL);
    vkDestroyPipeline(device, pipeline, NULL);
    vkDestroyShaderModule(device, shader, NULL);
    vkDestroyPipelineLayout(device, pl, NULL);
    vkDestroyDescriptorPool(device, pool, NULL);
    vkDestroyDescriptorSetLayout(device, layout, NULL);
    for (unsigned i = 0; i < 4; i++) vkDestroyBufferView(device, views[i], NULL);
    vkDestroyBuffer(device, buffer, NULL);
    vkFreeMemory(device, allocation, NULL);
    vkDestroyDevice(device, NULL);
    vkDestroyInstance(instance, NULL);
}

int main(int argc, char **argv)
{
    int reference = argc == 2 && strcmp(argv[1], "--reference") == 0;
    CHECK(argc == 1 || reference);
    char device[VK_MAX_PHYSICAL_DEVICE_NAME_SIZE];
    if (reference) puts("Reference run only (no Underlay device checks)");
    vulkan(reference ? NULL : device);
    puts("Vulkan RGB32 passed");
    opengl(reference ? NULL : device);
    puts("OpenGL RGB32 passed");
}

// ======================================================================== //
// Copyright 2025-2025 Stefan Zellmann                                      //
//                                                                          //
// Licensed under the Apache License, Version 2.0 (the "License");          //
// you may not use this file except in compliance with the License.         //
// You may obtain a copy of the License at                                  //
//                                                                          //
//     http://www.apache.org/licenses/LICENSE-2.0                           //
//                                                                          //
// Unless required by applicable law or agreed to in writing, software      //
// distributed under the License is distributed on an "AS IS" BASIS,        //
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. //
// See the License for the specific language governing permissions and      //
// limitations under the License.                                           //
// ======================================================================== //

// std
#include <climits>
#include <fstream>
#include <map>
// os
#ifdef _WIN32
# ifndef WIN32_LEAN_AND_MEAN
#   define WIN32_LEAN_AND_MEAN
# endif
# include <Windows.h>
# ifdef min
#  undef min
# endif
# ifdef max
#   undef max
# endif
# ifdef OPAQUE
#   undef OPAQUE
# endif
#endif
#ifdef __GNUC__
# ifndef __EMSCRIPTEN__
#  include <execinfo.h>
# endif
# include <sys/time.h>
#endif
#ifdef INTERACTIVE
# include <SDL3/SDL.h>
# define IMGUI_DISABLE_INCLUDE_IMCONFIG_H
# include "imgui_impl_sdl3.h"
# include "imgui_impl_sdlrenderer3.h"
# include "tfe.h"
#endif
// stb_image
#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb/stb_image_write.h"
// owl
#ifdef RTCORE
#include <owl/owl.h>
#endif
#ifdef OWL_IS_FAKE
# undef __CUDACC__
#endif
// ours
#include "pipeline.h"
#include "thread_pool.h"
#include "for_each.h"
#include "dvr_course-common.h"
#include "dvr_course-common.cuh"

#ifndef RTCORE
static thread_local vecmath::vec2i launchIndex;
static thread_local vecmath::vec2i launchDims;
#endif

#ifdef RTCORE
// dummy ray-gen data (we pass all data through launch parms!)
struct RayGenData {};
OWLVarDecl rayGenVars[]
= {
   { nullptr /* sentinel to mark end of list */ }
};

// map C++ to owl types:
template<typename T>
OWLDataType mapOwlType(const T &t) { return OWL_USER_TYPE(t); }
OWLDataType mapOwlType(RawPointer) { return OWL_RAW_POINTER; }
OWLDataType mapOwlType(OptixTraversableHandle) { return OWL_GROUP; }
OWLDataType mapOwlType(bool) { return OWL_BOOL; }
OWLDataType mapOwlType(int) { return OWL_INT; }
OWLDataType mapOwlType(vecmath::vec2i) { return OWL_INT2; }
OWLDataType mapOwlType(vecmath::vec3i) { return OWL_INT3; }
OWLDataType mapOwlType(vecmath::vec4i) { return OWL_INT4; }
OWLDataType mapOwlType(float) { return OWL_FLOAT; }
OWLDataType mapOwlType(vecmath::vec2f) { return OWL_FLOAT2; }
OWLDataType mapOwlType(vecmath::vec3f) { return OWL_FLOAT3; }
OWLDataType mapOwlType(vecmath::vec4f) { return OWL_FLOAT4; }
// ... TODO
#endif

namespace dvr_course {

inline double getCurrentTime()
{
#ifdef _WIN32
  SYSTEMTIME tp; GetSystemTime(&tp);
  /*
     Please note: we are not handling the "leap year" issue.
 */
  size_t numSecsSince2020
      = tp.wSecond
      + (60ull) * tp.wMinute
      + (60ull * 60ull) * tp.wHour
      + (60ull * 60ul * 24ull) * tp.wDay
      + (60ull * 60ul * 24ull * 365ull) * (tp.wYear - 2020);
  return double(numSecsSince2020 + tp.wMilliseconds * 1e-3);
#else
  struct timeval tp; gettimeofday(&tp,nullptr);
  return double(tp.tv_sec) + double(tp.tv_usec)/1E6;
#endif
}

#ifndef RTCORE
const vec2i getLaunchIndex(void)
{ return launchIndex; }

const vec2i getLaunchDims(void)
{ return launchDims; }

const bool debug(void) {
  return launchIndex.x == launchDims.x/2 && launchIndex.y == launchDims.y/2;
}
#endif

static bool loadXF(std::string xfFile, dvr_course::Transfunc &tf) {
  std::ifstream in(xfFile,std::ios::binary);

  if (!in.good()) {
    return false;
  }

  in.read((char *)&tf.opacity, sizeof(tf.opacity));
  in.read((char *)&tf.valueRange, sizeof(tf.valueRange));
  in.read((char *)&tf.relRange, sizeof(tf.relRange));

  int numValues;
  in.read((char *)&numValues, sizeof(numValues));

  if (numValues <= 0) {
    return false;
  }

  std::vector<vec4f> rgbaLUT(numValues);
  in.read((char *)rgbaLUT.data(), sizeof(rgbaLUT[0]) * rgbaLUT.size());
  tf.setLUT(rgbaLUT);

  return true;
}

static bool saveXF(std::string xfFile, const dvr_course::Transfunc &tf) {
  std::ofstream out(xfFile,std::ios::binary);

  if (!out.good()) {
    return false;
  }

  out.write((const char *)&tf.opacity, sizeof(tf.opacity));
  out.write((const char *)&tf.valueRange, sizeof(tf.valueRange));
  out.write((const char *)&tf.relRange, sizeof(tf.relRange));

  int numValues = (int)tf.getLUT().size();
  out.write((const char *)&numValues, sizeof(numValues));

  out.write((const char *)tf.getLUT().data(), sizeof(tf.getLUT()[0]) * tf.getLUT().size());

  return true;
}

struct Pipeline::Impl
{
  Impl(Pipeline *parent, std::string name) : parent(parent), name(name) {}
  Impl(int argc, char *argv[], Pipeline *parent, std::string name)
    : parent(parent), name(name)
  {
    parseCommandLine(argc,argv);
    if (!xfFile.empty()) {
      if (loadXF(xfFile,ourTransfunc)) {
        transfuncs.resize(1);
        transfuncs[0] = &ourTransfunc;
      }
    }

#ifdef INTERACTIVE
    if (!transfuncs.empty()) {
      tfe.resize(1);
      tfe[0].init(*transfuncs[0]);
    }
#endif
  }
  ~Impl() = default;

  void parseCommandLine(int argc, char *argv[])
  {
    for (int i = 1; i < argc; ++i) {
      std::string arg = argv[i];
      if (arg == "--bgcolor") {
        bgcolor.r = std::stof(argv[++i]);
        bgcolor.g = std::stof(argv[++i]);
        bgcolor.b = std::stof(argv[++i]);
      } else if (arg == "--sample-limit") {
        sampleLimit = atoi(argv[++i]);
      } else if (arg == "--xf") {
        xfFile = argv[++i];
      } else if (arg == "-win"  || arg == "--win" || arg == "--size") {
        cmdline.width  = std::atoi(argv[++i]);
        cmdline.height = std::atoi(argv[++i]);
      } else if (arg == "-fovy") {
        cmdline.camera.fovy = std::stof(argv[++i]);
      } else if (arg == "--camera") {
        cmdline.camera.vp.x = std::stof(argv[++i]);
        cmdline.camera.vp.y = std::stof(argv[++i]);
        cmdline.camera.vp.z = std::stof(argv[++i]);
        cmdline.camera.vi.x = std::stof(argv[++i]);
        cmdline.camera.vi.y = std::stof(argv[++i]);
        cmdline.camera.vi.z = std::stof(argv[++i]);
        cmdline.camera.vu.x = std::stof(argv[++i]);
        cmdline.camera.vu.y = std::stof(argv[++i]);
        cmdline.camera.vu.z = std::stof(argv[++i]);
      }
    }
  }

  void init(Frame *frame, Camera *camera)
  {
    if (!fb || !camera) {
      fprintf(stderr,"Pipeline invalid on init, aborting...\n");
      abort();
    }

    if (transfuncUpdateHandler) {
      for (int i=0; i<transfuncs.size(); ++i) {
        transfuncUpdateHandler(transfuncs[i],i);
      }
    }
#ifdef INTERACTIVE
    if (!headless) {
      manip = CameraManip(camera, width, height);

      if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_GAMEPAD))
        throw std::runtime_error("failed to initialize SDL");
    
      Uint32 window_flags =
          SDL_WINDOW_OPENGL | SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIDDEN;
      sdl_window = SDL_CreateWindow(name.c_str(), width, height, window_flags);
    
      if (sdl_window == nullptr)
        throw std::runtime_error("failed to create SDL window");
    
      sdl_renderer = SDL_CreateRenderer(sdl_window, nullptr);
    
      SDL_SetWindowPosition(
          sdl_window, SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED);
      if (sdl_renderer == nullptr) {
        SDL_DestroyWindow(sdl_window);
        SDL_Quit();
        throw std::runtime_error("Failed to create SDL renderer");
      }
    
      SDL_ShowWindow(sdl_window);

      ImGui::CreateContext();
      ImGui::StyleColorsDark();

      ImGui_ImplSDL3_InitForSDLRenderer(sdl_window, sdl_renderer);
      ImGui_ImplSDLRenderer3_Init(sdl_renderer);

      for (int i=0; i<tfe.size(); ++i) {
        tfe[i].setSDL3Renderer(sdl_renderer);
      }
    }
#endif

#ifdef WITH_CUDA
    cudaEventCreate(&last);
    cudaEventCreate(&now);
#endif

#ifdef RTCORE
    initOWL();
#endif
  }

#ifdef RTCORE
  bool initOWLContext()
  {
    if (!owl.context) {
      owl.context = owlContextCreate(nullptr,1);
    }

    return owl.context != nullptr;
  }

  bool initOWLModule()
  {
    if (!owl.module && owl.ptxCode!=nullptr) {
      owl.module = owlModuleCreate(owl.context,owl.ptxCode);
    }

    return owl.module != nullptr;
  }

  bool initOWLRayGen()
  {
    if (!owl.rayGen && owl.module && owl.rayGenName) {
      owl.rayGen = owlRayGenCreate(owl.context,
                                   owl.module,
                                   owl.rayGenName,
                                   sizeof(RayGenData),
                                   rayGenVars,-1);
    }

    return owl.rayGen != nullptr;
  }

  bool initOWLLaunchParams()
  {
    if (!owl.launchParams && owl.context && owl.launchParamsDecl) {
      owl.launchParams = owlParamsCreate(owl.context,
                                         owl.sizeOfLaunchParamsStruct,
                                         owl.launchParamsDecl,
                                         -1);
    }

    return owl.launchParams != nullptr;
  }

  bool initOWL()
  {
    if (!initOWLContext()) return false;
    if (!initOWLModule()) return false;
    if (!initOWLRayGen()) return false;
    if (!initOWLLaunchParams()) return false;
    owlBuildPrograms(owl.context);
    owlBuildPipeline(owl.context);
    owlBuildSBT(owl.context);
    return true;
  }

  void updateLaunchParams()
  {
    for (auto &it : owl.lpMap) {
      std::string name = it.first;
      const LP &lp = it.second;
      if (lp.type == OWL_FLOAT) {
        float f1 = *(float *)lp.value;
        owlParamsSet1f(owl.launchParams, name.c_str(), f1);
      }
      else if (lp.type == OWL_FLOAT2) {
        vec2f f2 = *(vec2f *)lp.value;
        owlParamsSet2f(owl.launchParams, name.c_str(), f2.x, f2.y);
      }
      else if (lp.type == OWL_FLOAT3) {
        vec3f f3 = *(vec3f *)lp.value;
        owlParamsSet3f(owl.launchParams, name.c_str(), f3.x, f3.y, f3.z);
      }
      else if (lp.type == OWL_FLOAT4) {
        vec4f f4 = *(vec4f *)lp.value;
        owlParamsSet4f(owl.launchParams, name.c_str(), f4.x, f4.y, f4.z, f4.w);
      }
      else if (lp.type == OWL_INT) {
        int i1 = *(int *)lp.value;
        owlParamsSet1i(owl.launchParams, name.c_str(), i1);
      }
      else if (lp.type == OWL_INT2) {
        vec2i i2 = *(vec2i *)lp.value;
        owlParamsSet2i(owl.launchParams, name.c_str(), i2.x, i2.y);
      }
      else if (lp.type == OWL_INT3) {
        vec3i i3 = *(vec3i *)lp.value;
        owlParamsSet3i(owl.launchParams, name.c_str(), i3.x, i3.y, i3.z);
      }
      else if (lp.type == OWL_INT4) {
        vec4i i4 = *(vec4i *)lp.value;
        owlParamsSet4i(owl.launchParams, name.c_str(), i4.x, i4.y, i4.z, i4.w);
      }
      else if (lp.type == OWL_BOOL) {
        bool b1 = *(bool *)lp.value;
        owlParamsSet1b(owl.launchParams, name.c_str(), b1);
      }
      else if (lp.type == OWL_RAW_POINTER) {
        char **raw = (char **)lp.value;
        owlParamsSetPointer(owl.launchParams, name.c_str(), *raw);
      }
      else if (lp.type == OWL_GROUP) {
        OWLGroup group = (OWLGroup)lp.value;
        owlParamsSetGroup(owl.launchParams, name.c_str(), group);
      }
      else if (lp.type >= OWL_USER_TYPE_BEGIN) {
        owlParamsSetRaw(owl.launchParams, name.c_str(), lp.value);
      }
    }
  }
#endif

  void cleanup()
  {
#ifdef INTERACTIVE
    if (fbTexture)
      SDL_DestroyTexture(fbTexture);
#endif

#ifdef RTCORE
    owlRayGenRelease(owl.rayGen);
    owlModuleRelease(owl.module);
    owlContextDestroy(owl.context);
#endif

#ifdef WITH_CUDA
    cudaEventDestroy(last);
    cudaEventDestroy(now);
#endif
  }

  void clearFramebuffer(const vec4f &rgba = vec4f(0.f), float depth = 0.f)
  {
    int width = fb->width; int height = fb->height;
    auto *fbPointer = fb->fbPointer;
    auto *fbDepth = fb->fbDepth;
    auto *accumBuffer = fb->accumBuffer;
  #ifdef WITH_CUDA
    cuda::for_each(/*TODO: stream*/0, 0, width, 0, height,
  #elif defined(__EMSCRIPTEN__)
    serial::for_each(0, width, 0, height,
  #else
    parallel::for_each(pool, 0, width, 0, height,
  #endif
      [=] __device__ (int x, int y) {
        int pixelID = x+y*width;
        if (fbPointer) {
          fbPointer[pixelID] = make_rgba(rgba);
        }

        if (fbDepth) {
          fbDepth[pixelID] = depth;
        }

        if (accumBuffer) {
          accumBuffer[pixelID] = vec4f(0.f);
        }
      });
  }

  void setFrame(Frame *frame)
  {
    fb = frame;
    if (cmdline.width>0 && cmdline.height>0) {
      width = cmdline.width;
      height = cmdline.height;
      fb->resize(width,height);
      clearFramebuffer();
    } else {
      width = fb->width;
      height = fb->height;
    }
  }

  void setCamera(Camera *cam)
  {
    if (cmdline.camera.vu != vec3f(0.f)) {
      float fovy = cmdline.camera.fovy;
      if (fovy<1e-3f) {
        fovy=90.f;
      }
      fovy = fovy*M_PI/180.f;
      cam->setOrientation(cmdline.camera.vp,cmdline.camera.vi,cmdline.camera.vu,fovy);
    }
  }

  void setTransfunc(Transfunc *tf, int index)
  {
    if (index >= transfuncs.size()) {
      transfuncs.resize(index+1);
#ifdef INTERACTIVE
      tfe.resize(index+1);
#endif
    }
    transfuncs[index] = tf;
    assert(transfuncs[index] != nullptr);
#ifdef INTERACTIVE
    tfe[index].init(*transfuncs[index]);
#else
    if (transfuncs[index]->size < 300) {
      std::vector<vec4f> newLUT(300);
      resampleLUT(newLUT,transfuncs[index]->getLUT());
      transfuncs[index]->setLUT(newLUT);
    }
#endif
    if (transfuncUpdateHandler) {
      transfuncUpdateHandler(tf,index);
    }
  }

  void setHistogram(const std::vector<int> &hist, int index)
  {
    if (index >= transfuncs.size()) {
      transfuncs.resize(index+1);
#ifdef INTERACTIVE
      tfe.resize(index+1);
#endif
    }
#ifdef INTERACTIVE
    tfe[index].setHistogram(hist);
#endif
  }

  void pollEvents(bool &quit)
  {
#ifdef INTERACTIVE
    quit = false;
    SDL_Event event;
    while (SDL_PollEvent(&event)) {
      // imgui:
      ImGui_ImplSDL3_ProcessEvent(&event);
      ImGuiIO& io = ImGui::GetIO();
      // quit:
      if (event.type == SDL_EVENT_QUIT) {
        quit = true;
        return;
      }
      if (event.type == SDL_EVENT_WINDOW_CLOSE_REQUESTED
          && event.window.windowID == SDL_GetWindowID(sdl_window)) {
        quit = true;
        return;
      }
      // resize
      if (event.type == SDL_EVENT_WINDOW_RESIZED) {
        if (fb != nullptr) {
          fb->resize(event.window.data1, event.window.data2);
          updates.frameUpdate = true;
        }
      }
      // mouse events
      if (!io.WantCaptureMouse) {
        SDL_Keymod mods = SDL_GetModState();

        CameraManip::Modifier mod = CameraManip::NoMod;
        if ((mods & (SDL_KMOD_LSHIFT | SDL_KMOD_RSHIFT)) != 0)
          mod = (CameraManip::Modifier)(mod | CameraManip::Shift);
        if ((mods & (SDL_KMOD_LCTRL  | SDL_KMOD_RCTRL))  != 0)
          mod = (CameraManip::Modifier)(mod | CameraManip::Ctrl);
        if ((mods & (SDL_KMOD_LALT   | SDL_KMOD_RALT))   != 0)
          mod = (CameraManip::Modifier)(mod | CameraManip::Alt);

        if (event.type == SDL_EVENT_MOUSE_BUTTON_DOWN) {
          SDL_MouseButtonEvent button = event.button;
          CameraManip::MouseButton ourButton{CameraManip::Left};
          if (button.button == SDL_BUTTON_LEFT) ourButton = CameraManip::Left;
          if (button.button == SDL_BUTTON_MIDDLE) ourButton = CameraManip::Middle;
          if (button.button == SDL_BUTTON_RIGHT) ourButton = CameraManip::Right;
          manip.handleMouseDown(button.x,button.y,ourButton,mod);
        }
        if (event.type == SDL_EVENT_MOUSE_BUTTON_UP) {
          SDL_MouseButtonEvent button = event.button;
          CameraManip::MouseButton ourButton{CameraManip::Left};
          if (button.button == SDL_BUTTON_LEFT) ourButton = CameraManip::Left;
          if (button.button == SDL_BUTTON_MIDDLE) ourButton = CameraManip::Middle;
          if (button.button == SDL_BUTTON_RIGHT) ourButton = CameraManip::Right;
          manip.handleMouseUp(button.x,button.y,ourButton,mod);
        }
        if (event.type == SDL_EVENT_MOUSE_MOTION) {
          SDL_MouseMotionEvent motion = event.motion;
          updates.cameraUpdate = manip.handleMouseMove(motion.x,motion.y,mod);
        }
      }
      // keyboard events
      if (!io.WantCaptureKeyboard) {
        if (event.type == SDL_EVENT_KEY_DOWN) {
          // our own:
          if (event.key.key == 'c'  && (event.key.mod & SDL_KMOD_SHIFT)) {
            std::cout << "(C)urrent camera:" << std::endl;
            std::cout << "- from :" << manip.camera->getPosition() << std::endl;
            std::cout << "- poi  :" << manip.camera->getPOI() << std::endl;
            std::cout << "- upVec:" << manip.camera->getUp() << std::endl;
            //std::cout << "- frame:" << manip.camera->getFrame() << std::endl;

            const vec3f vp = manip.camera->getPosition();
            const vec3f vi = manip.camera->getPOI();
            const vec3f vu = manip.camera->getUp();
            const float fovy = manip.camera->getFovyInDegrees();
            std::cout << "(suggested cmdline format, for apps that support this:) "
                      << std::endl
                      << " --camera"
                      << " " << vp.x << " " << vp.y << " " << vp.z
                      << " " << vi.x << " " << vi.y << " " << vi.z
                      << " " << vu.x << " " << vu.y << " " << vu.z
                      << " -fovy " << fovy
                      << std::endl;
          }
          if (event.key.key == 't'  && (event.key.mod & SDL_KMOD_SHIFT)) {
            std::string xfFile = "dvr-course.xf";
            if (saveXF(xfFile,*transfuncs[tfID])) {
              std::cout << "Saved transfer function to " << xfFile << std::endl;
            }
          }
          if (event.key.key == '1' && (event.key.mod & SDL_KMOD_SHIFT)) {
            std::vector<uint32_t> pixels(fb->width*fb->height);
#ifdef WITH_CUDA
            cudaMemcpy(pixels.data(),
                       fb->fbPointer,
                       fb->width*fb->height*sizeof(uint32_t),
                       cudaMemcpyDeviceToHost);
#else
            memcpy(pixels.data(),
                   fb->fbPointer,
                   fb->width*fb->height*sizeof(uint32_t));
#endif
            std::string pngFile = "screenshot.png";
            stbi_flip_vertically_on_write(1);
            stbi_write_png(pngFile.c_str(), width, height, 4, pixels.data(), 4 * width);
            std::cout << "Saved screenshot to " << pngFile << std::endl;
          }
          // give app chance to intercept:
          SDL_KeyboardEvent key = event.key;
          if (keyDownHandler) {
            // TODO: check if in ascii range
            keyDownHandler(key.key);
          }
        }
      }
    }
#endif
  }

  void checkForUpdates(bool &cameraUpdate, bool &frameUpdate, bool &transfuncUpdate)
  {
    cameraUpdate = updates.cameraUpdate;
    frameUpdate = updates.frameUpdate;
    transfuncUpdate = updates.transfuncUpdate;

    updates.cameraUpdate = false;
    updates.frameUpdate = false;
    updates.transfuncUpdate = false;
  }

  void beginTiming()
  {
#ifdef WITH_CUDA
    cudaEventRecord(last);
#else
    t_last = getCurrentTime();
#endif
  }

  void endTiming()
  {
#ifdef WITH_CUDA
    cudaEventRecord(now);
    cudaEventSynchronize(now);
    float ms = 0.0f;
    cudaEventElapsedTime(&ms, last, now);
    double elapsed = ms/1000.0;
#else
    t_now = getCurrentTime();
    if (avg_t <= 0) {
      avg_t = t_now-t_last;
    }
    double elapsed = t_now-t_last;
#endif
    avg_t = 0.8*avg_t + 0.2*elapsed;
  }

  void present(const uint32_t *pixels, int w, int h)
  {
#ifdef INTERACTIVE
    if (!fbTexture || width != w || height != h) {
      if (fbTexture) {
        SDL_DestroyTexture(fbTexture);
      }
      width = w;
      height = h;
      fbTexture = SDL_CreateTexture(sdl_renderer,
          SDL_PIXELFORMAT_RGBA32,
          SDL_TEXTUREACCESS_STREAMING,
          width,
          height);

      manip.vpWidth = width;
      manip.vpHeight = height;
    }

    SDL_UpdateTexture(fbTexture,
        nullptr,
        pixels,
        width * sizeof(uint32_t));

    ImGui_ImplSDLRenderer3_NewFrame();
    ImGui_ImplSDL3_NewFrame();

    ImGui::NewFrame();

    //ImGuiWindowFlags window_flags = ImGuiWindowFlags_NoDocking
    //    | ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoCollapse
    //    | ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoMove
    //    | ImGuiWindowFlags_NoBringToFrontOnFocus | ImGuiWindowFlags_NoNavFocus;

    ImGui::Begin("Settings");//, nullptr, window_flags);
    ImGui::LabelText("##TFE", "TFE");
    if (transfuncs.size() == 1) {
      if (tfe[0].drawImmediate()) {
        if (transfuncUpdateHandler) {
          transfuncUpdateHandler(transfuncs[0],0);
        }
      }
    } else {
      if (ImGui::BeginTabBar("Lookup Tables")) {
        for (int i=0; i<transfuncs.size(); ++i) {
          ImGui::PushID(i);
          if (ImGui::BeginTabItem(std::to_string(i).c_str())) {
            if (tfe[i].drawImmediate()) {
              if (transfuncUpdateHandler) {
                transfuncUpdateHandler(transfuncs[i],i);
              }
            }
            ImGui::EndTabItem();
            tfID = i;
          }
          ImGui::PopID();
        }
        ImGui::EndTabBar();
      }
    }

    ImGui::LabelText("##General", "General");

    ImGui::LabelText("##FPS", "FPS %.2f",1.f/fmaxf(avg_t,1e-8f));

    // App-side params
    if (!uiParams.empty()) {
      ImGui::LabelText("##App", "App");
      for (int i=0; i<uiParams.size(); ++i) {
        UIParam &p = uiParams[i];

        // labels for sliders and other vector inputs:
        std::string labelX = p.name+"_X";
        std::string labelY = p.name+"_Y";
        std::string labelZ = p.name+"_Z";
        if (p.config.alternativeNames.size()>0) labelX = p.config.alternativeNames[0];
        if (p.config.alternativeNames.size()>1) labelY = p.config.alternativeNames[1];
        if (p.config.alternativeNames.size()>2) labelZ = p.config.alternativeNames[2];

        if (p.type == UIParam::Bool) {
          if (ImGui::Checkbox(p.name.c_str(), p.asBool.b)) {
            parent->resetAccumulation();
          }
        }
        if (p.type == UIParam::Int) {
          if (ImGui::InputInt(p.name.c_str(), p.asInt.i)) {
            *p.asInt.i = clamp(*p.asInt.i, p.asInt.mini, p.asInt.maxi);
            parent->resetAccumulation();
          }
        }
        if (p.type == UIParam::Float) {
          if (ImGui::SliderFloat(
                p.name.c_str(), p.asFloat.f, p.asFloat.minf, p.asFloat.maxf)) {
            parent->resetAccumulation();
          }
        }
        if (p.type == UIParam::Vec2f) {
          if (ImGui::SliderFloat(
                labelX.c_str(), &p.asVec2f.v->x, p.asVec2f.minv.x, p.asVec2f.maxv.x)) {
            parent->resetAccumulation();
          }
          if (ImGui::SliderFloat(
                labelY.c_str(), &p.asVec2f.v->y, p.asVec2f.minv.y, p.asVec2f.maxv.y)) {
            parent->resetAccumulation();
          }
        }
        if (p.type == UIParam::Vec3i) {
          if (ImGui::InputInt(labelX.c_str(), &p.asVec3i.v->x)) {
            p.asVec3i.v->x = clamp(p.asVec3i.v->x, p.asVec3i.minv.x, p.asVec3i.maxv.x);
            parent->resetAccumulation();
          }
          if (ImGui::InputInt(labelY.c_str(), &p.asVec3i.v->y)) {
            p.asVec3i.v->y = clamp(p.asVec3i.v->y, p.asVec3i.minv.y, p.asVec3i.maxv.y);
            parent->resetAccumulation();
          }
          if (ImGui::InputInt(labelZ.c_str(), &p.asVec3i.v->z)) {
            p.asVec3i.v->z = clamp(p.asVec3i.v->z, p.asVec3i.minv.z, p.asVec3i.maxv.z);
            parent->resetAccumulation();
          }
        }
        if (p.type == UIParam::Vec3f) {
          if (p.config.hint & Pipeline::UIConfig::Color) {
            float clr[4]={p.asVec3f.v->x,p.asVec3f.v->y,p.asVec3f.v->z,1.f};
            if (ImGui::ColorEdit4(p.name.c_str(), clr)) {
              p.asVec3f.v->x = clamp(clr[0], p.asVec3f.minv.x, p.asVec3f.maxv.x);
              p.asVec3f.v->y = clamp(clr[1], p.asVec3f.minv.y, p.asVec3f.maxv.y);
              p.asVec3f.v->z = clamp(clr[2], p.asVec3f.minv.z, p.asVec3f.maxv.z);
              parent->resetAccumulation();
            }
          } else {
            if (ImGui::SliderFloat(
                  labelX.c_str(), &p.asVec3f.v->x, p.asVec3f.minv.x, p.asVec3f.maxv.x)) {
              parent->resetAccumulation();
            }
            if (ImGui::SliderFloat(
                  labelY.c_str(), &p.asVec3f.v->y, p.asVec3f.minv.y, p.asVec3f.maxv.y)) {
              parent->resetAccumulation();
            }
            if (ImGui::SliderFloat(
                  labelZ.c_str(), &p.asVec3f.v->z, p.asVec3f.minv.z, p.asVec3f.maxv.z)) {
              parent->resetAccumulation();
            }
          }
        }
        if (p.type == UIParam::Select) {
          std::string opt = p.asSelect.options[*p.asSelect.o];
          if (ImGui::BeginCombo(p.name.c_str(), opt.c_str())) {
            for (size_t o=0; o<p.asSelect.options.size(); ++o) {
              bool selected = p.asSelect.options[o]==opt;
              if (ImGui::Selectable(p.asSelect.options[o].c_str(), selected)) {
                *p.asSelect.o = o;
              }
            }
            ImGui::EndCombo();
          }
        }
        if (p.type == UIParam::Func) {
          if (ImGui::Button(p.name.c_str())) {
            p.asFunc.f();
          }
        }
      }
    }
    ImGui::End();

    ImGui::Render();

    SDL_SetRenderDrawColorFloat(sdl_renderer, bgcolor.r, bgcolor.g, bgcolor.b, 1.f);
    SDL_RenderClear(sdl_renderer);
    SDL_RenderTextureRotated(
        sdl_renderer,
        fbTexture,
        nullptr,
        nullptr,
        0.0,
        nullptr,
        SDL_FLIP_VERTICAL);
    ImGui_ImplSDLRenderer3_RenderDrawData(ImGui::GetDrawData(), sdl_renderer);
    SDL_RenderPresent(sdl_renderer);
#else
    // non-interactive: dump to png
    std::string fileName = name+".png";
    stbi_flip_vertically_on_write(1);
    stbi_write_png(fileName.c_str(), width, height, 4, pixels, 4 * width);
    printf("Output: %s\n", fileName.c_str());
    printf("FPS: %.2f\n",1.f/fmaxf(avg_t,1e-8f));
#endif
  }

  Pipeline *parent{nullptr};
  bool headless{false}; // suppress window creation in interactive mode
#ifdef INTERACTIVE
  SDL_Window *sdl_window{nullptr};
  SDL_Renderer *sdl_renderer{nullptr};
  SDL_Texture *fbTexture{nullptr};
  CameraManip manip;
  Pipeline::KeyDownHandler keyDownHandler = 0;
  std::vector<TFE> tfe;
  int tfID{0};
#endif
  Pipeline::TransfuncUpdateHandler transfuncUpdateHandler = 0;
  Frame *fb{nullptr};
  std::vector<Transfunc *> transfuncs;
  Transfunc ourTransfunc;
  int width{512};
  int height{512};
  std::string name;
  vec3f bgcolor{0.1f, 0.1f, 0.1f};
#ifdef INTERACTIVE
  int sampleLimit{INT_MAX};
#else
  int sampleLimit{1};
#endif
  std::string xfFile;
#ifndef __EMSCRIPTEN__
  thread_pool pool{std::thread::hardware_concurrency()};
#endif
  // timing:
#ifdef WITH_CUDA
  cudaEvent_t last, now;
  double avg_t;
#else
  double t_last{0.0}, t_now{0.0}, avg_t{0.0};
#endif

  // cmdline overwrites:
  struct {
    struct {
      vec3f vp = vec3f(0.f);
      vec3f vu = vec3f(0.f);
      vec3f vi = vec3f(0.f);
      float fovy = 70;
    } camera;
    int width{-1};
    int height{-1};
  } cmdline;

  // app-side params:
  struct UIParam
  {
    std::string name;
    enum { Bool, Int, Float, Vec2f, Vec3i, Vec3f, Select, Func, } type;
    struct {
      bool *b;
    } asBool;
    struct {
      int *i;
      int mini;
      int maxi;
    } asInt;
    struct {
      float *f;
      float minf;
      float maxf;
    } asFloat;
    struct {
      vec2f *v;
      vec2f minv;
      vec2f maxv;
    } asVec2f;
    struct {
      vec3i *v;
      vec3i minv;
      vec3i maxv;
    } asVec3i;
    struct {
      vec3f *v;
      vec3f minv;
      vec3f maxv;
    } asVec3f;
    struct {
      std::vector<std::string> options;
      int *o;
    } asSelect;
    struct {
      std::function<void(void)> f;
    } asFunc;
    Pipeline::UIConfig config;
  };
  std::vector<UIParam> uiParams;

  void uiParam(UIParam p) { uiParams.push_back(p); }

#ifdef RTCORE
  struct LP
  {
    OWLDataType type;
    void *value;
  };

  struct {
    OWLContext  context{nullptr};
    OWLModule   module{nullptr};
    OWLRayGen   rayGen{nullptr};
    OWLParams   launchParams{nullptr};
    const char *rayGenName{nullptr};
    const char *ptxCode{nullptr};
    OWLVarDecl *launchParamsDecl{nullptr};
    size_t      sizeOfLaunchParamsStruct{0ull};
    std::map<std::string,LP> lpMap;
  } owl;
#else
  std::vector<Pipeline::RayGen> rayGens;
  std::string rayGenName;
#endif

  struct {
    bool cameraUpdate{false};
    bool frameUpdate{false};
    bool transfuncUpdate{false};
  } updates;
};

Pipeline::Pipeline(std::string name) : impl(new Impl(this,name)) {}
Pipeline::Pipeline(int argc, char *argv[], std::string name)
  : impl(new Impl(argc,argv,this,name))
{}

Pipeline::~Pipeline() {
  impl->cleanup();
}

void Pipeline::setHeadless(bool headless) {
  impl->headless = headless;
}

void Pipeline::markCameraUpdate() {
  impl->updates.cameraUpdate = true;
}

void Pipeline::markFrameUpdate() {
  impl->updates.frameUpdate = true;
}

void Pipeline::markTransfuncUpdate() {
  impl->updates.transfuncUpdate = true;
}

void Pipeline::initRT(Pipeline::RTConfig rtConfig) {
#ifdef RTCORE
  impl->owl.ptxCode = rtConfig.ptxCode;
  impl->owl.launchParamsDecl = rtConfig.launchParamsDecl;
  impl->owl.sizeOfLaunchParamsStruct = rtConfig.sizeOfLaunchParamsStruct;
#else
  impl->rayGens = rtConfig.rayGens;
#endif
}

void Pipeline::setRayGen(const char *name) {
#ifdef RTCORE
  impl->owl.rayGenName = name;
  if (impl->owl.rayGen) {
    owlRayGenRelease(impl->owl.rayGen);
    impl->owl.rayGen = nullptr;
    impl->initOWLRayGen();
    owlBuildPrograms(impl->owl.context);
    owlBuildPipeline(impl->owl.context);
    owlBuildSBT(impl->owl.context);
  }
#else
  impl->rayGenName = name;
#endif
}

#ifdef RTCORE
OWLContext Pipeline::owlContext() {
  impl->initOWLContext();
  if (!impl->owl.context) {
    fprintf(stderr,"%s\n","WARNING: owl.context null and cannot call initOWLContext()");
    return 0;
  }
  return impl->owl.context;
}

OWLModule Pipeline::owlModule() {
  impl->initOWLModule();
  if (!impl->owl.module) {
    fprintf(stderr,"%s\n","WARNING: owl.module null and cannot call initOWLModule()");
    return 0;
  }
  return impl->owl.module;
}

OWLParams Pipeline::owlLaunchParams() {
  impl->initOWLLaunchParams();
  if (!impl->owl.launchParams) {
    fprintf(stderr,"%s\n",
        "WARNING: owl.launchParams null and cannot call initOWLLaunchParams()");
    return 0;
  }
  return impl->owl.launchParams;
}
#endif

/*
  launch param interface:
*/
#ifdef RTCORE
#define DEF_LAUNCH_PARM_FUNC(T)                               \
T &Pipeline::launchParam(std::string name, T &value) {        \
  impl->owl.lpMap[name] = {mapOwlType(T{}),(void *)&value};   \
  return value;                                               \
}
#else
#define DEF_LAUNCH_PARM_FUNC(T)                               \
T &Pipeline::launchParam(std::string name, T &value) {        \
  return value;                                               \
}
#endif

DEF_LAUNCH_PARM_FUNC(bool)
DEF_LAUNCH_PARM_FUNC(int)
DEF_LAUNCH_PARM_FUNC(vec2i)
DEF_LAUNCH_PARM_FUNC(vec3i)
DEF_LAUNCH_PARM_FUNC(vec4i)
DEF_LAUNCH_PARM_FUNC(float)
DEF_LAUNCH_PARM_FUNC(vec2f)
DEF_LAUNCH_PARM_FUNC(vec3f)
DEF_LAUNCH_PARM_FUNC(vec4f)
DEF_LAUNCH_PARM_FUNC(box1f)
DEF_LAUNCH_PARM_FUNC(box3f)
DEF_LAUNCH_PARM_FUNC(RawPointer)
#ifdef RTCORE
DEF_LAUNCH_PARM_FUNC(OptixTraversableHandle)
#endif

void Pipeline::setFrame(Frame *f) {
  fb = f; impl->setFrame(f);
}

void Pipeline::setCamera(Camera *cam) {
  camera = cam; impl->setCamera(cam);
}

/*
  transfuncs:
*/
void Pipeline::setTransfunc(Transfunc *tf, int index) {
  impl->setTransfunc(tf,index);
}

Transfunc *Pipeline::getTransfunc(int index) const {
  return impl->transfuncs[index];
}

bool Pipeline::transfuncValid(int index) const {
  return impl->transfuncs.size() > index && impl->transfuncs[index] != nullptr;
}

/*
  histogram:
*/
void Pipeline::setHistogram(const std::vector<int> &hist, int index)
{
  impl->setHistogram(hist,index);
}

// ui params:
void Pipeline::uiParam(std::string name,
                       bool *b,
                       const UIConfig &config)
{
  Impl::UIParam parm;
  parm.name = name;
  parm.type = Impl::UIParam::Bool;
  parm.asBool.b = b;
  parm.config = config;
  impl->uiParam(parm);
}

void Pipeline::uiParam(std::string name,
                       int *i,
                       int mini,
                       int maxi,
                       const UIConfig &config)
{
  Impl::UIParam parm;
  parm.name = name;
  parm.type = Impl::UIParam::Int;
  parm.asInt.i = i;
  parm.asInt.mini = mini;
  parm.asInt.maxi = maxi;
  parm.config = config;
  impl->uiParam(parm);
}

void Pipeline::uiParam(std::string name,
                       float *f,
                       float minf,
                       float maxf,
                       const UIConfig &config)
{
  Impl::UIParam parm;
  parm.name = name;
  parm.type = Impl::UIParam::Float;
  parm.asFloat.f = f;
  parm.asFloat.minf = minf;
  parm.asFloat.maxf = maxf;
  parm.config = config;
  impl->uiParam(parm);
}

void Pipeline::uiParam(std::string name,
                       vec2f *v,
                       vec2f minv,
                       vec2f maxv,
                       const UIConfig &config)
{
  Impl::UIParam parm;
  parm.name = name;
  parm.type = Impl::UIParam::Vec2f;
  parm.asVec2f.v = v;
  parm.asVec2f.minv = minv;
  parm.asVec2f.maxv = maxv;
  parm.config = config;
  impl->uiParam(parm);
}

void Pipeline::uiParam(std::string name,
                       vec3i *v,
                       vec3i minv,
                       vec3i maxv,
                       const UIConfig &config)
{
  Impl::UIParam parm;
  parm.name = name;
  parm.type = Impl::UIParam::Vec3i;
  parm.asVec3i.v = v;
  parm.asVec3i.minv = minv;
  parm.asVec3i.maxv = maxv;
  parm.config = config;
  impl->uiParam(parm);
}

void Pipeline::uiParam(std::string name,
                       vec3f *v,
                       vec3f minv,
                       vec3f maxv,
                       const UIConfig &config)
{
  Impl::UIParam parm;
  parm.name = name;
  parm.type = Impl::UIParam::Vec3f;
  parm.asVec3f.v = v;
  parm.asVec3f.minv = minv;
  parm.asVec3f.maxv = maxv;
  parm.config = config;
  impl->uiParam(parm);
}

void Pipeline::uiParam(std::string name,
                       const std::vector<std::string> &options,
                       int *o,
                       const UIConfig &config)
{
  Impl::UIParam parm;
  parm.name = name;
  parm.type = Impl::UIParam::Select;
  parm.asSelect.options = options;
  parm.asSelect.o = o;
  parm.config = config;
  impl->uiParam(parm);
}

void Pipeline::uiParam(std::string name,
                       std::function<void(void)> f,
                       const UIConfig &config)
{
  Impl::UIParam parm;
  parm.name = name;
  parm.type = Impl::UIParam::Func;
  parm.asFunc.f = f;
  parm.config = config;
  impl->uiParam(parm);
}

bool Pipeline::isRunning() {
  if (!isValid()) {
    fprintf(stderr,"Pipeline invalid, aborting...\n");
    abort();
  }

  bool quit = false, cameraUpdate = false, frameUpdate = false, transfuncUpdate = false;
  if (!impl->headless)
    impl->pollEvents(quit);
  running = !quit;
#ifndef INTERACTIVE
  running = (frameID < impl->sampleLimit-1);
#endif

  impl->checkForUpdates(cameraUpdate,frameUpdate,transfuncUpdate);

  if (frameUpdate) {
    camera->setAspect((float)fb->width/fb->height);
    cameraUpdate = true;
  }

  if (transfuncUpdate && impl->transfuncUpdateHandler) {
    for (int i=0; i<impl->transfuncs.size(); ++i) {
      impl->transfuncUpdateHandler(impl->transfuncs[i],i);
    }
  }

  if (!running)
    return false;

  bool resetAccum = false;

  if (cameraUpdate || frameUpdate || transfuncUpdate)
    resetAccum = true;

#ifdef INTERACTIVE
  if (!impl->headless) {
    int tfID = impl->tfID;
    if (transfuncValid(tfID)) {
      if (impl->tfe[tfID].lutUpdated()) {
        impl->transfuncs[tfID]->setLUT(impl->tfe[tfID].getLUT());
        resetAccum = true;
      }
      if (impl->tfe[tfID].rangeUpdated()) {
        impl->transfuncs[tfID]->valueRange = impl->tfe[tfID].getRange();
        resetAccum = true;
      }
      if (impl->tfe[tfID].scaleUpdated()) {
        impl->transfuncs[tfID]->opacity = impl->tfe[tfID].getOpacityScale();
        resetAccum = true;
      }
    }
  }
#endif

  if (resetAccum)
    frameID = 0;
  else
    frameID++;

  return running;
}

void Pipeline::launch() {
  if (!isValid()) {
    fprintf(stderr,"Pipeline invalid, aborting...\n");
    abort();
  }

  if (!initialized) {
    initialized = true;
    impl->init(fb, camera);
    // as side effect, isRunning() polls events for the first time:
    isRunning();
    // fall-through (first time is always running):
  }

  // we can launch a pipeline w/o a rayGen or launch function set, but we won't
  // proceed beyond this point (launching and timing the function, and we also
  // don't clear the frame!):
#ifdef RTCORE
  impl->updateLaunchParams();
  if (!impl->owl.rayGen)
    return;
#else
  RayGen rayGen;
  for (auto &rg: impl->rayGens) {
    if (rg.name == impl->rayGenName) {
      rayGen = rg;
      break;
    }
  }
  auto func = rayGen.func;
  if (!func)
    return;
#endif

  if (frameID == 0)
    impl->clearFramebuffer();

  if (frameID < impl->sampleLimit) {
    impl->beginTiming();
#ifdef RTCORE
    owlLaunch2D(impl->owl.rayGen, fb->width, fb->height, impl->owl.launchParams);
#else
    parallel::for_each(impl->pool, 0, fb->width, 0, fb->height,
      [&](int x, int y) {
        launchDims = {fb->width,fb->height};
        launchIndex = {x,y};
        func();
      });
#endif
    impl->endTiming();
  }
}

void Pipeline::present() const {
  if (!isValid()) {
    fprintf(stderr,"Pipeline invalid, aborting...\n");
    abort();
  }

#ifdef WITH_CUDA
  std::vector<uint32_t> hostData(fb->width*fb->height);
  cudaMemcpy(hostData.data(), fb->fbPointer, fb->width*fb->height*sizeof(uint32_t),
             cudaMemcpyDeviceToHost);
  impl->present(hostData.data(), fb->width, fb->height);
#else
  impl->present(fb->fbPointer, fb->width, fb->height);
#endif
}

void Pipeline::resetAccumulation() {
  frameID = 0;
}

void Pipeline::launch2D(const vec2i ldims)
{
  if (!isValid()) {
    fprintf(stderr,"Pipeline invalid, aborting...\n");
    abort();
  }

  if (!initialized) {
    initialized = true;
    impl->init(fb, camera);
    // as side effect, isRunning() polls events for the first time:
    isRunning();
    // fall-through (first time is always running):
  }

  // we can launch a pipeline w/o a rayGen or launch function set, but we won't
  // proceed beyond this point (launching and timing the function, and we also
  // don't clear the frame!):
#ifdef RTCORE
  impl->updateLaunchParams();
  if (!impl->owl.rayGen)
    return;
#else
  RayGen rayGen;
  for (auto &rg: impl->rayGens) {
    if (rg.name == impl->rayGenName) {
      rayGen = rg;
      break;
    }
  }
  auto func = rayGen.func;
  if (!func)
    return;
#endif

  impl->beginTiming();
#ifdef RTCORE
  owlLaunch2D(impl->owl.rayGen, ldims.x, ldims.y, impl->owl.launchParams);
#else
  parallel::for_each(impl->pool, 0, ldims.x, 0, ldims.y,
    [&](int x, int y) {
      launchDims = ldims;
      launchIndex = {x,y};
      func();
    });
#endif
  impl->endTiming();
}

void Pipeline::setKeyDownHandler(KeyDownHandler kdh) {
#ifdef INTERACTIVE
  impl->keyDownHandler = kdh;
#endif
}

void Pipeline::setTransfuncUpdateHandler(TransfuncUpdateHandler tuh) {
  impl->transfuncUpdateHandler = tuh;
}

} // namespace dvr_course



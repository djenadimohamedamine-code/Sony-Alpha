#pragma once

#include <algorithm>
#include <cmath>

namespace video {

enum class EasingCurve {
    Linear,
    EaseIn,
    EaseOut,
    EaseInOut
};

struct CropWindow {
    float uvMinX = 0.0f;
    float uvMinY = 0.0f;
    float uvMaxX = 1.0f;
    float uvMaxY = 1.0f;
};

/**
 * @brief Interpolateur temporel par courbes de Bezier cubiques pour le zoom
 *        numerique OpenGL fluide (avec interpolation simultanee du point pivot).
 */
class ZoomInterpolator {
public:
    void setCurve(EasingCurve curve) noexcept { curve_ = curve; }
    EasingCurve getCurve() const noexcept { return curve_; }

    void setZoomImmediate(float zoom) noexcept {
        active_ = false;
        currentZoom_ = std::clamp(zoom, 1.0f, 4.0f);
        targetZoom_ = currentZoom_;
        startZoom_ = currentZoom_;
    }

    void setPivotImmediate(float px, float py) noexcept {
        active_ = false;
        currentPivotX_ = std::clamp(px, 0.0f, 1.0f);
        currentPivotY_ = std::clamp(py, 0.0f, 1.0f);
        targetPivotX_ = currentPivotX_;
        targetPivotY_ = currentPivotY_;
        startPivotX_ = currentPivotX_;
        startPivotY_ = currentPivotY_;
    }

    void startTransition(
        float targetZoom,
        float targetPivotX,
        float targetPivotY,
        float durationSec,
        EasingCurve curve
    ) noexcept {
        startZoom_ = currentZoom_;
        startPivotX_ = currentPivotX_;
        startPivotY_ = currentPivotY_;

        targetZoom_ = std::clamp(targetZoom, 1.0f, 4.0f);
        targetPivotX_ = std::clamp(targetPivotX, 0.0f, 1.0f);
        targetPivotY_ = std::clamp(targetPivotY, 0.0f, 1.0f);

        durationSec_ = std::clamp(durationSec, 0.05f, 15.0f);
        elapsedSec_ = 0.0f;
        curve_ = curve;
        active_ = true;
    }

    // Modes broadcast predefinis
    void triggerSlowPushIn(float pivotX, float pivotY) noexcept {
        startTransition(1.80f, pivotX, pivotY, 5.0f, EasingCurve::EaseInOut);
    }

    void triggerPunchIn(float pivotX, float pivotY) noexcept {
        startTransition(2.50f, pivotX, pivotY, 0.75f, EasingCurve::EaseOut);
    }

    void triggerKenBurns(float anchorX, float anchorY) noexcept {
        // Si le pivot est encore centre, cree un leger mouvement panoramique + zoom
        const float destX = (std::abs(anchorX - 0.5f) < 0.03f) ? 0.60f : anchorX;
        const float destY = (std::abs(anchorY - 0.5f) < 0.03f) ? 0.42f : anchorY;
        startTransition(1.75f, destX, destY, 8.0f, EasingCurve::EaseInOut);
    }

    void triggerReset() noexcept {
        startTransition(1.0f, 0.5f, 0.5f, 1.2f, EasingCurve::EaseInOut);
    }

    void update(float dtSec) noexcept {
        if (!active_) {
            return;
        }
        elapsedSec_ += std::max(0.0f, dtSec);
        const float u = std::clamp(elapsedSec_ / durationSec_, 0.0f, 1.0f);
        const float eased = evaluateCurve(u, curve_);

        currentZoom_ = startZoom_ + (targetZoom_ - startZoom_) * eased;
        currentPivotX_ = startPivotX_ + (targetPivotX_ - startPivotX_) * eased;
        currentPivotY_ = startPivotY_ + (targetPivotY_ - startPivotY_) * eased;

        if (u >= 1.0f) {
            currentZoom_ = targetZoom_;
            currentPivotX_ = targetPivotX_;
            currentPivotY_ = targetPivotY_;
            active_ = false;
        }
    }

    float getCurrentZoom() const noexcept { return currentZoom_; }
    float getCurrentPivotX() const noexcept { return currentPivotX_; }
    float getCurrentPivotY() const noexcept { return currentPivotY_; }
    bool isAnimating() const noexcept { return active_; }

    float getProgress() const noexcept {
        if (!active_) return 0.0f;
        return std::clamp(elapsedSec_ / durationSec_, 0.0f, 1.0f);
    }

    /**
     * @brief Calcule la fenetre UV [0..1] exacte affichee par le shader GLSL.
     */
    static CropWindow computeCropWindow(float zoom, float pivotX, float pivotY) noexcept {
        const float safeZoom = std::max(zoom, 1.0f);
        const float span = 1.0f / safeZoom;
        const float halfSpan = span * 0.5f;

        const float cx = std::clamp(pivotX, halfSpan, 1.0f - halfSpan);
        const float cy = std::clamp(pivotY, halfSpan, 1.0f - halfSpan);

        CropWindow win;
        win.uvMinX = cx - halfSpan;
        win.uvMinY = cy - halfSpan;
        win.uvMaxX = cx + halfSpan;
        win.uvMaxY = cy + halfSpan;
        return win;
    }

private:
    static float sampleCubic(float a1, float a2, float t) noexcept {
        const float inv = 1.0f - t;
        return 3.0f * inv * inv * t * a1 + 3.0f * inv * t * t * a2 + t * t * t;
    }

    static float sampleCubicDerivative(float a1, float a2, float t) noexcept {
        const float inv = 1.0f - t;
        return 3.0f * inv * inv * a1 + 6.0f * inv * t * (a2 - a1) + 3.0f * t * t * (1.0f - a2);
    }

    static float evaluateCubicBezier(float u, float x1, float y1, float x2, float y2) noexcept {
        if (u <= 0.0f) return 0.0f;
        if (u >= 1.0f) return 1.0f;

        float t = u;
        for (int i = 0; i < 4; ++i) {
            const float xErr = sampleCubic(x1, x2, t) - u;
            const float dx = sampleCubicDerivative(x1, x2, t);
            if (std::abs(xErr) < 1e-5f) {
                return sampleCubic(y1, y2, t);
            }
            if (std::abs(dx) < 1e-5f) {
                break;
            }
            t = std::clamp(t - xErr / dx, 0.0f, 1.0f);
        }

        float lo = 0.0f;
        float hi = 1.0f;
        t = u;
        for (int i = 0; i < 12; ++i) {
            const float xVal = sampleCubic(x1, x2, t);
            if (std::abs(xVal - u) < 1e-5f) {
                break;
            }
            if (u > xVal) lo = t;
            else hi = t;
            t = 0.5f * (lo + hi);
        }
        return sampleCubic(y1, y2, t);
    }

    static float evaluateCurve(float u, EasingCurve curve) noexcept {
        switch (curve) {
            case EasingCurve::Linear:
                return u;
            case EasingCurve::EaseIn:
                return evaluateCubicBezier(u, 0.42f, 0.0f, 1.0f, 1.0f);
            case EasingCurve::EaseOut:
                return evaluateCubicBezier(u, 0.0f, 0.0f, 0.58f, 1.0f);
            case EasingCurve::EaseInOut:
                return evaluateCubicBezier(u, 0.42f, 0.0f, 0.58f, 1.0f);
        }
        return u;
    }

    EasingCurve curve_ = EasingCurve::EaseInOut;
    bool active_ = false;
    float elapsedSec_ = 0.0f;
    float durationSec_ = 1.0f;

    float startZoom_ = 1.0f;
    float currentZoom_ = 1.0f;
    float targetZoom_ = 1.0f;

    float startPivotX_ = 0.5f;
    float currentPivotX_ = 0.5f;
    float targetPivotX_ = 0.5f;

    float startPivotY_ = 0.5f;
    float currentPivotY_ = 0.5f;
    float targetPivotY_ = 0.5f;
};

} // namespace video

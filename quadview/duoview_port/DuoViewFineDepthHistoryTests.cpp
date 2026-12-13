#include "DuoViewFineDepthHistory.hpp"

#include <cmath>
#include <stdexcept>

using namespace uevr::duoview::stereo;

void close(float actual, float expected) {
    if (std::abs(actual-expected)>1.e-5f) throw std::runtime_error("Fine depth reprojection mismatch");
}

int main() {
    FineDepthCamera previous{{1.5f,.1f,1.2f,-.15f},{0,0,0,1},{0,0,0},100};
    auto current=previous;
    auto identity=fine_depth_reprojection(current,previous);
    for (unsigned row=0;row<3;++row) {
        for (unsigned col=0;col<3;++col) close(identity.rows[row][col],row==col ? 1.f : 0.f);
        close(identity.rows[row][3],0);
    }
    if (identity.previous_projection!=previous.projection) return 1;

    current.position={.03f,-.02f,-.1f};
    const auto translated=fine_depth_reprojection(current,previous);
    close(translated.rows[0][3],3);
    close(translated.rows[1][3],-2);
    close(translated.rows[2][3],10);

    current.position={};
    const float yaw=.2f;
    current.orientation={0,std::sin(yaw/2),0,std::cos(yaw/2)};
    const auto rotated=fine_depth_reprojection(current,previous);
    close(rotated.rows[0][2],-std::sin(yaw));  // -Z OpenXR forward converted to +Z
    close(rotated.rows[2][2],std::cos(yaw));
    close(rotated.rows[2][0],std::sin(yaw));

    previous.orientation=current.orientation;
    const auto same_pose=fine_depth_reprojection(current,previous);
    for (unsigned row=0;row<3;++row)
        for (unsigned col=0;col<3;++col) close(same_pose.rows[row][col],row==col ? 1.f : 0.f);

    // scale_fine_depth_camera: {1,1,1} with arbitrary recenter/origin preserves relative reprojection.
    const float ryaw=1.57079632679f; // +90 deg
    const std::array<float,4> recenter_90{0.f,std::sin(ryaw*.5f),0.f,std::cos(ryaw*.5f)};
    const std::array<float,3> origin{1.f,2.f,3.f};
    FineDepthCamera s_prev{{1.5f,.1f,1.2f,-.15f},{0,0,0,1},{1.02f,2.f,2.9f},100.f};
    FineDepthCamera s_curr{{1.5f,.1f,1.2f,-.15f},{0,0,0,1},{1.12f,2.05f,2.7f},100.f};
    const auto raw_rep=fine_depth_reprojection(s_curr,s_prev);
    auto u_prev=s_prev, u_curr=s_curr;
    scale_fine_depth_camera(u_prev,recenter_90,origin,{1.f,1.f,1.f},s_prev.position,true);
    scale_fine_depth_camera(u_curr,recenter_90,origin,{1.f,1.f,1.f},s_curr.position,true);
    const auto unit_rep=fine_depth_reprojection(u_curr,u_prev);
    for (unsigned r=0;r<3;++r) for (unsigned c=0;c<4;++c) close(unit_rep.rows[r][c],raw_rep.rows[r][c]);

    // scale_fine_depth_camera: 3x/1x/1.5x gains with identity recenter + unscaled eye_mid offset.
    FineDepthCamera g_prev{{1.5f,0.f,1.2f,0.f},{0,0,0,1},{0.f,0.f,0.f},100.f};
    FineDepthCamera g_curr{{1.5f,0.f,1.2f,0.f},{0,0,0,1},{.13f,0.f,-.1f},100.f};
    scale_fine_depth_camera(g_prev,{0,0,0,1},{0,0,0},{3.f,1.f,1.5f},{0.f,0.f,0.f},true);
    scale_fine_depth_camera(g_curr,{0,0,0,1},{0,0,0},{3.f,1.f,1.5f},{.1f,0.f,-.1f},true); // eye_rel.x = +0.03 unscaled
    const auto gain_rep=fine_depth_reprojection(g_curr,g_prev);
    close(gain_rep.rows[0][3],33.f); // (0.1*3 + 0.03) * 100
    close(gain_rep.rows[1][3],0.f);
    close(gain_rep.rows[2][3],15.f); // (-(-0.1)*1.5) * 100
}

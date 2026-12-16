"""Quet 3D: iPhone TrueDepth (Record3D, USB) -> Point Cloud / Mesh.
python scanner.py board   : tao to marker de in
python scanner.py         : chay app
"""
import sys, time, threading
from collections import deque
from pathlib import Path
import numpy as np
import cv2

# ---- Cau hinh (don vi: met) ----
RING_R = 0.125      # ban kinh vong marker (A3). A4: 0.085, A2: 0.175
MARK = 0.030        # canh marker, DO LAI sau khi in
N_MARK = 10
SCALE = 1.000       # he so bu ti le = kich thuoc that / kich thuoc do duoc
N_FRAMES = 25       # so khung lay trung vi moi lan chup
VOXEL = 0.0005
OUT = Path("output")

DICT = cv2.aruco.getPredefinedDictionary(cv2.aruco.DICT_4X4_50)
DETECTOR = cv2.aruco.ArucoDetector(DICT, cv2.aruco.DetectorParameters())


def marker_corners(i):
    a = 2 * np.pi * i / N_MARK
    x, y, h = RING_R * np.cos(a), RING_R * np.sin(a), MARK / 2
    return np.array([[x-h, y+h, 0], [x+h, y+h, 0], [x+h, y-h, 0], [x-h, y-h, 0]], np.float32)


def make_board(dpi=300):
    ppm = dpi / 0.0254
    size = int((2 * RING_R + MARK + 0.01) * ppm)
    img = np.full((size, size), 255, np.uint8)
    s = int(MARK * ppm)
    for i in range(N_MARK):
        cx, cy = marker_corners(i)[:, :2].mean(axis=0)
        u, v = int(size/2 + cx*ppm - s/2), int(size/2 - cy*ppm - s/2)
        img[v:v+s, u:u+s] = cv2.aruco.generateImageMarker(DICT, i, s)
    from PIL import Image
    Image.fromarray(img).save("marker_board.pdf", resolution=dpi)
    print(f"Da tao marker_board.pdf ({size/ppm*1000:.0f} mm). In ti le 100%.")


def board_pose(rgb, K):
    corners, ids, _ = DETECTOR.detectMarkers(cv2.cvtColor(rgb, cv2.COLOR_RGB2GRAY))
    if ids is None:
        return None, 0
    pairs = [(marker_corners(i), c[0]) for c, i in zip(corners, ids.ravel()) if i < N_MARK]
    if len(pairs) < 2:
        return None, len(pairs)
    obj = np.concatenate([p[0] for p in pairs])
    pix = np.concatenate([p[1] for p in pairs])
    ok, rvec, tvec = cv2.solvePnP(obj, pix, K, None)
    if not ok:
        return None, len(pairs)
    proj, _ = cv2.projectPoints(obj, rvec, tvec, K, None)
    if np.sqrt(((proj[:, 0] - pix) ** 2).sum(1).mean()) > 2.0:   # loi chieu lai (px)
        return None, len(pairs)
    T = np.eye(4)
    T[:3, :3] = cv2.Rodrigues(rvec)[0]
    T[:3, 3] = tvec.ravel()
    return T, len(pairs)    # board -> camera


class Camera:
    def __init__(self):
        self.frames = deque(maxlen=N_FRAMES)
        self.lock = threading.Lock()
        self.count = 0
        self.stream = None

    def connect(self):
        from record3d import Record3DStream
        devs = Record3DStream.get_connected_devices()
        if not devs:
            raise RuntimeError("Khong thay iPhone")
        self.stream = Record3DStream()
        self.stream.on_new_frame = self._on_frame
        self.stream.on_stream_stopped = lambda: None
        self.stream.connect(devs[0])

    def _on_frame(self):
        depth = np.array(self.stream.get_depth_frame(), np.float32)
        rgb = np.array(self.stream.get_rgb_frame())
        c = self.stream.get_intrinsic_mat()
        h, w = depth.shape
        sx, sy = w / rgb.shape[1], h / rgb.shape[0]
        K = np.array([[c.fx*sx, 0, c.tx*sx], [0, c.fy*sy, c.ty*sy], [0, 0, 1]], np.float64)
        rgb = cv2.resize(rgb, (w, h))
        with self.lock:
            self.frames.append((depth, rgb, K))
            self.count += 1


def unmirror(depth, rgb, K):
    """Camera truoc co the bi lat guong: thu ca hai, lay ban thay nhieu marker hon."""
    T, n = board_pose(rgb, K)
    K2 = K.copy()
    K2[0, 2] = rgb.shape[1] - 1 - K[0, 2]
    rgb2 = np.ascontiguousarray(rgb[:, ::-1])
    T2, n2 = board_pose(rgb2, K2)
    if n2 > n:
        return depth[:, ::-1], rgb2, K2, T2, n2
    return depth, rgb, K, T, n


def make_cloud(depth, K, T):
    import open3d as o3d
    d = np.where(np.isfinite(depth), depth, 0)
    gy, gx = np.gradient(d)
    d = np.where(np.hypot(gx, gy) < 0.004, d, 0)          # bo diem mep vat
    v, u = np.nonzero((d > 0.15) & (d < 0.8))
    z = d[v, u]
    cam = np.c_[(u - K[0, 2]) * z / K[0, 0], (v - K[1, 2]) * z / K[1, 1], z]
    p = (cam - T[:3, 3]) @ T[:3, :3]                      # camera -> board
    keep = ((p[:, 2] > 0.003) & (p[:, 2] < 0.32) &
            (np.hypot(p[:, 0], p[:, 1]) < RING_R - MARK/2 - 0.005))
    pc = o3d.geometry.PointCloud(o3d.utility.Vector3dVector(p[keep]))
    if len(pc.points) < 100:
        return pc
    pc, _ = pc.remove_statistical_outlier(20, 2.0)
    pc.estimate_normals(o3d.geometry.KDTreeSearchParamHybrid(radius=0.004, max_nn=30))
    center = -T[:3, :3].T @ T[:3, 3]
    pc.orient_normals_towards_camera_location(center)
    ray = center - np.asarray(pc.points)
    ray /= np.linalg.norm(ray, axis=1, keepdims=True)
    good = np.nonzero((ray * np.asarray(pc.normals)).sum(1) > 0.34)[0]   # < 70 do
    return pc.select_by_index(good)


def run():
    import open3d as o3d
    from open3d.visualization import gui, rendering
    cam = Camera()
    views = []
    app = gui.Application.instance
    app.initialize()
    win = app.create_window("Quet 3D", 1280, 800)
    em = win.theme.font_size
    scene = gui.SceneWidget()
    scene.scene = rendering.Open3DScene(win.renderer)
    scene.scene.set_background([0.12, 0.12, 0.14, 1])
    panel = gui.Vert(0.5*em, gui.Margins(em, em, em, em))
    preview = gui.ImageWidget(o3d.geometry.Image(np.zeros((240, 320, 3), np.uint8)))
    status = gui.Label("Bam 'Ket noi iPhone'")
    state = {"mode": "points", "mesh": None, "last": 0, "until": None, "fitted": False}

    def merged():
        pc = o3d.geometry.PointCloud()
        for v in views:
            pc += v
        return pc.voxel_down_sample(VOXEL) if views else pc

    def redraw():
        scene.scene.clear_geometry()
        pc = merged()
        if len(pc.points) == 0:
            return
        mat = rendering.MaterialRecord()
        if state["mode"] == "points":
            mat.shader, mat.point_size = "defaultUnlit", 2.0
            mat.base_color = [0.4, 0.9, 1.0, 1]
            geo = pc
        else:
            if state["mesh"] is None:
                mesh, dens = o3d.geometry.TriangleMesh.create_from_point_cloud_poisson(pc, depth=8)
                dens = np.asarray(dens)
                mesh.remove_vertices_by_mask(dens < np.quantile(dens, 0.05))
                mesh = mesh.crop(pc.get_axis_aligned_bounding_box())
                mesh.compute_vertex_normals()
                state["mesh"] = mesh
            mat.shader = "defaultLit"
            mat.base_color = [0.75, 0.75, 0.75, 1]
            geo = state["mesh"]
        scene.scene.add_geometry("model", geo, mat)
        if not state["fitted"]:
            box = pc.get_axis_aligned_bounding_box()
            scene.setup_camera(60, box, box.get_center())
            state["fitted"] = True
        status.text = f"{len(views)} goc, {len(pc.points)} diem"

    def set_mode(m):
        state["mode"] = m
        redraw()

    def connect():
        try:
            cam.connect()
            status.text = "Da ket noi"
        except Exception as e:
            status.text = str(e)

    def capture():
        if cam.stream is None:
            status.text = "Chua ket noi"
            return
        with cam.lock:
            cam.frames.clear()
        state["until"] = time.time() + 10
        status.text = "Dang chup, giu yen..."

    def finish_capture():
        with cam.lock:
            frames = list(cam.frames)
        stack = np.stack([f[0] for f in frames])
        stack = np.where(np.isfinite(stack) & (stack > 0), stack, np.nan)
        valid = np.isfinite(stack).sum(0) > N_FRAMES // 2
        depth = np.zeros(valid.shape, np.float32)
        depth[valid] = np.nanmedian(stack[:, valid], axis=0)
        depth, _, K, T, n = unmirror(depth, frames[-1][1], frames[-1][2])
        if T is None:
            status.text = f"Khong du marker (thay {n})"
            return
        pc = make_cloud(depth, K, T)
        if len(pc.points) < 100:
            status.text = "Khong co diem cua vat"
            return
        if views:   # tinh chinh ICP, chi nhan neu lech nho
            reg = o3d.pipelines.registration.registration_icp(
                pc, merged(), 0.003, np.eye(4),
                o3d.pipelines.registration.TransformationEstimationPointToPlane())
            moved = np.linalg.norm(reg.transformation[:3, :3] @ pc.get_center()
                                   + reg.transformation[:3, 3] - pc.get_center())
            if reg.fitness > 0.3 and moved < 0.003:
                pc.transform(reg.transformation)
        views.append(pc)
        state["mesh"] = None
        redraw()

    def undo():
        if views:
            views.pop()
            state["mesh"] = None
            redraw()

    def flatness():
        pc = merged()
        if len(pc.points) < 500:
            status.text = "Chua du diem"
            return
        eq, idx = pc.segment_plane(0.002, 3, 1000)
        pts = np.asarray(pc.points)[idx]
        err = np.abs(pts @ eq[:3] + eq[3]) / np.linalg.norm(eq[:3])
        status.text = f"Mat lon nhat: RMS {np.sqrt((err**2).mean())*1000:.2f} mm"

    def export():
        pc = merged()
        if len(pc.points) == 0:
            status.text = "Chua co du lieu"
            return
        OUT.mkdir(exist_ok=True)
        name = time.strftime("scan_%Y%m%d_%H%M%S")
        out = o3d.geometry.PointCloud(pc)
        out.scale(1000 * SCALE, center=np.zeros(3))       # xuat don vi mm
        o3d.io.write_point_cloud(str(OUT / f"{name}.ply"), out)
        if state["mesh"] is not None:
            m = o3d.geometry.TriangleMesh(state["mesh"])
            m.scale(1000 * SCALE, center=np.zeros(3))
            m.compute_triangle_normals()
            o3d.io.write_triangle_mesh(str(OUT / f"{name}.stl"), m)
        status.text = f"Da luu output/{name}"

    for text, fn in [("Ket noi iPhone", connect), ("Chup goc nay", capture),
                     ("Xoa goc cuoi", undo), ("Che do: Point Cloud", lambda: set_mode("points")),
                     ("Che do: Mesh Preview", lambda: set_mode("mesh")),
                     ("Do do phang", flatness), ("Xuat PLY / STL", export)]:
        b = gui.Button(text)
        b.set_on_clicked(fn)
        panel.add_child(b)
    panel.add_child(preview)
    panel.add_child(status)

    def layout(ctx):
        r = win.content_rect
        pw = 22 * em
        panel.frame = gui.Rect(r.x, r.y, pw, r.height)
        scene.frame = gui.Rect(r.x + pw, r.y, r.width - pw, r.height)

    def tick():
        if state["until"]:
            if len(cam.frames) >= N_FRAMES:
                state["until"] = None
                finish_capture()
                return True
            if time.time() > state["until"]:
                state["until"] = None
                status.text = "Mat tin hieu tu iPhone"
                return True
        if cam.count and time.time() - state["last"] > 0.2 and not state["until"]:
            state["last"] = time.time()
            with cam.lock:
                d, rgb, K = cam.frames[-1]
            _, rgb, _, T, n = unmirror(d, rgb, K)
            img = np.ascontiguousarray(cv2.resize(rgb, (320, 240)))
            cv2.putText(img, f"marker: {n}", (8, 24), 0, 0.7,
                        (0, 255, 0) if T is not None else (255, 0, 0), 2)
            preview.update_image(o3d.geometry.Image(img))
            return True
        return False

    win.add_child(scene)
    win.add_child(panel)
    win.set_on_layout(layout)
    win.set_on_tick_event(tick)
    app.run()


if __name__ == "__main__":
    make_board() if "board" in sys.argv else run()
import json, sys, numpy as np, torch, wave, struct, os
from pathlib import Path
out = Path(sys.argv[1]); inp = sys.argv[2]; out.mkdir(parents=True, exist_ok=True)
from nam.data import wav_to_np, np_to_wav
from nam.train import core
from nam.models.losses import multi_resolution_stft_loss, mse, esr
from nam.models.content_hash import weights_hash
def f32(name, a): np.asarray(a, dtype='<f4').tofile(out/name)
meta = {}
# 1. forward fixtures
for i in range(2):
    d = json.load(open(f"/tmp/nam/ref/sub{i}.nam"))
    json.dump(d, open(out/f"sub{i}.nam","w"))
    f32(f"sub{i}_x.f32", np.load(f"/tmp/nam/ref/sub{i}_x.npy")); f32(f"sub{i}_y.f32", np.load(f"/tmp/nam/ref/sub{i}_y.npy"))
    meta[f"sub{i}"] = {"loudness": d["metadata"]["loudness"], "gain": d["metadata"]["gain"]}
c = json.load(open("/tmp/nam/ref/container.nam"))
json.dump(c, open(out/"container.nam","w"))
meta["container_hash"] = c["metadata"]["weights_hash"]
# 2. losses
torch.manual_seed(1)
p = torch.randn(2, 8192)*0.2; t = torch.randn(2, 8192)*0.2 + 0.5*p
f32("loss_p.f32", p.numpy()); f32("loss_t.f32", t.numpy())
from nam._dependencies.auraloss.freq import MultiResolutionSTFTLoss
meta["mrstft"] = multi_resolution_stft_loss(p, t, MultiResolutionSTFTLoss()).item()
meta["mse"] = mse(p, t).item(); meta["esr"] = esr(p, t).item()
# 3. synthetic capture -> latency/check/dataset
x = wav_to_np(inp)
D = 17
xd = np.concatenate([np.zeros(D), x[:-D]])
y = 0.4*np.tanh(6.0*xd)
y = np.convolve(y, [0.6, 0.3, 0.1])[:len(y)]
np_to_wav(y, out/"synthetic_output.wav")  # 24-bit
yp = str(out/"synthetic_output.wav")
ver, strong = core._detect_input_version(inp)
lat = core._analyze_latency(None, ver, inp, yp, silent=True)
final = core._get_final_latency(lat)
chk = core._check_data(inp, yp, ver, final, True)
dc = core._get_data_config(ver, inp, yp, 8192, final)
dc["common"]["nx"] = 6347
from nam.data import init_dataset, Split, get_joint_dataset_hooks, apply_joint_dataset_hooks
tr = init_dataset(dc, Split.TRAIN); va = init_dataset(dc, Split.VALIDATION)
apply_joint_dataset_hooks(dataset_train=tr, dataset_validation=va, hooks=get_joint_dataset_hooks(dc["joint"]))
meta["synthetic"] = {"version": str(ver), "strong": strong, "latency": lat.model_dump(), "final": final,
  "checks": chk.model_dump(), "y_scale": tr._y_scale, "train_len": len(tr.x), "val_len": len(va.x),
  "train_items": len(tr), "train_y_sum": float(tr.y.double().sum()), "val_y0": float(va.y[6346]), "train_x0": float(tr.x[0])}
# md5 of input file
import hashlib; meta["input_md5"] = hashlib.md5(open(inp,'rb').read()).hexdigest()
json.dump(meta, open(out/"fixtures.json","w"), indent=1)
print(json.dumps(meta, indent=1))

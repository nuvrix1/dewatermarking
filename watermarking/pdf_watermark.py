"""Desktop interface for adding visible text to PDF copies."""
from pathlib import Path
from queue import Empty, Queue
import threading
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

from watermark_pdf import collect_files, validate, watermark_files


class PDFWatermarkGUI:
    def __init__(self, root):
        self.root = root
        root.title("PDF watermark")
        root.minsize(500, 400)
        self.sources = []
        self.text = tk.StringVar(root)
        self.output = tk.StringVar(root)
        self.settings = dict(density=9, opacity=0.15, base_size=36, angle=30,
                             color="#666666", font_path=None)
        self.jobs = Queue()
        self.cancel = threading.Event()
        self.busy = self.closing = False
        self.controls = []
        frame = ttk.Frame(root, padding=16)
        frame.pack(fill="both", expand=True)
        frame.columnconfigure(1, weight=1)
        frame.rowconfigure(1, weight=1)

        toolbar = ttk.Frame(frame)
        toolbar.grid(row=0, column=0, columnspan=3, sticky="ew", pady=(0, 10))
        toolbar.columnconfigure(2, weight=1)
        for index, (label, action) in enumerate((
                ("Add PDFs", self.add_files), ("Add folder", self.add_folder),
                ("Remove", self.remove), ("Settings", self.edit_settings))):
            button = ttk.Button(toolbar, text=label, command=action)
            button.grid(row=0, column=index, sticky="w", padx=(0, 6))
            self.controls.append(button)

        self.files = tk.Listbox(frame, height=7, selectmode="extended", exportselection=False)
        self.files.grid(row=1, column=0, columnspan=2, sticky="nsew")
        scroll = ttk.Scrollbar(frame, command=self.files.yview)
        scroll.grid(row=1, column=2, sticky="nsw")
        self.files.configure(yscrollcommand=scroll.set)
        self.files.bind("<Delete>", self.remove)
        self.controls.append(self.files)

        for index, (label, variable) in enumerate((
                ("Watermark text", self.text), ("Output folder", self.output)), 2):
            ttk.Label(frame, text=label).grid(row=index, column=0, sticky="w", padx=(0, 10))
            entry = ttk.Entry(frame, textvariable=variable)
            entry.grid(row=index, column=1, sticky="ew", pady=8)
            self.controls.append(entry)
            variable.trace_add("write", self.refresh)
        choose = ttk.Button(frame, text="Choose", command=self.choose_output)
        choose.grid(row=3, column=2, padx=(6, 0))
        self.controls.append(choose)
        self.progress = ttk.Progressbar(frame, maximum=1)
        self.progress.grid(row=4, column=0, columnspan=3, sticky="ew", pady=8)
        self.progress.grid_remove()
        self.results = ttk.Label(frame)
        self.results.grid(row=5, column=0, columnspan=2, sticky="w")
        self.start = ttk.Button(frame, text="Save copies", command=self.run)
        self.start.grid(row=5, column=2)
        self.stop = ttk.Button(frame, text="Cancel", command=self.cancel.set)
        self.refresh()
        root.protocol("WM_DELETE_WINDOW", self.close)

    def refresh(self, *_):
        enabled = self.sources and self.text.get().strip() and self.output.get().strip()
        self.start.configure(state="normal" if enabled and not self.busy else "disabled")
        if not self.busy:
            self.results.configure(text="")

    def add(self, paths):
        if not paths:
            return
        try:
            selected = collect_files(paths)
        except (OSError, ValueError) as error:
            messagebox.showerror("Input files", str(error), parent=self.root)
            return
        for path in selected:
            if path not in self.sources:
                self.files.insert("end", path.name)
                self.sources.append(path)
        self.refresh()

    def add_files(self):
        self.add(filedialog.askopenfilenames(parent=self.root, filetypes=[("PDF", "*.pdf")]))

    def add_folder(self):
        self.add(filedialog.askdirectory(parent=self.root, mustexist=True))

    def remove(self, _event=None):
        if self.busy:
            return
        for index in reversed(self.files.curselection()):
            self.sources.pop(index)
            self.files.delete(index)
        self.refresh()

    def choose_output(self):
        path = filedialog.askdirectory(parent=self.root)
        if path:
            self.output.set(path)

    def edit_settings(self):
        window = tk.Toplevel(self.root)
        window.title("Watermark settings")
        window.transient(self.root)
        window.columnconfigure(1, weight=1)
        values = {key: tk.StringVar(window, "" if value is None else str(value))
                  for key, value in self.settings.items()}
        fields = (("density", "Marks per page"), ("opacity", "Opacity (0 to 1)"),
                  ("base_size", "Maximum size (pt)"), ("angle", "Angle (degrees)"),
                  ("color", "Color (#RRGGBB)"), ("font_path", "Font file (optional)"))
        for row, (key, label) in enumerate(fields):
            ttk.Label(window, text=label).grid(row=row, column=0, sticky="w", padx=8, pady=5)
            ttk.Entry(window, textvariable=values[key]).grid(
                row=row, column=1, sticky="ew", padx=8, pady=5)

        def font():
            path = filedialog.askopenfilename(parent=window, filetypes=[("Fonts", "*.ttf *.otf")])
            if path:
                values["font_path"].set(path)

        def apply():
            try:
                settings = dict(density=int(values["density"].get()),
                                opacity=float(values["opacity"].get()),
                                base_size=float(values["base_size"].get()),
                                angle=float(values["angle"].get()),
                                color=values["color"].get(),
                                font_path=values["font_path"].get() or None)
                validate("A", **settings)
            except ValueError as error:
                messagebox.showerror("Watermark settings", str(error), parent=window)
                return
            self.settings = settings
            self.refresh()
            window.destroy()

        ttk.Button(window, text="Choose", command=font).grid(row=5, column=2, padx=8)
        ttk.Button(window, text="Apply", command=apply).grid(row=6, column=2, padx=8, pady=8)
        window.grab_set()

    def run(self):
        if self.busy:
            return
        paths, output, text = tuple(self.sources), Path(self.output.get()), self.text.get()
        try:
            validate(text, **self.settings)
        except ValueError as error:
            messagebox.showerror("Watermark", str(error), parent=self.root)
            return

        self.busy = True
        self.cancel.clear()
        for control in self.controls:
            control.configure(state="disabled")
        self.start.grid_remove()
        self.stop.grid(row=5, column=2)
        self.results.configure(text="")
        self.progress.configure(value=0)
        self.progress.grid()

        def progress(index, count, page, pages):
            self.jobs.put(("progress", (index - 1 + page / pages) / count))

        def work():
            try:
                result = watermark_files(paths, output, text, progress=progress,
                                         cancelled=self.cancel.is_set, **self.settings)
                self.jobs.put(("done", result))
            except Exception as error:
                self.jobs.put(("error", str(error)))

        threading.Thread(target=work, name="pdf-watermark").start()
        self.root.after(50, self.poll)

    def poll(self):
        try:
            while True:
                event, result = self.jobs.get_nowait()
                if event == "progress":
                    self.progress.configure(value=result)
                    continue
                break
        except Empty:
            self.root.after(50, self.poll)
            return
        self.busy = False
        if self.closing:
            self.root.destroy()
            return
        self.stop.grid_remove()
        self.start.grid()
        self.progress.grid_remove()
        for control in self.controls:
            control.configure(state="normal")
        self.refresh()
        if event == "error":
            messagebox.showerror("Output", result, parent=self.root)
            return
        files = ", ".join(path.name for path in result.files[:2])
        if len(result.files) > 2:
            files += f" (+{len(result.files) - 2})"
        self.results.configure(text=files, wraplength=280)
        if result.failed:
            detail = "\n".join(f"{name}: {error}" for name, error in result.failed)
            messagebox.showerror("Files without copies", detail, parent=self.root)

    def close(self):
        if self.busy:
            self.cancel.set()
            self.closing = True
            self.root.withdraw()
        else:
            self.root.destroy()


def main():
    root = tk.Tk()
    PDFWatermarkGUI(root)
    root.mainloop()


if __name__ == "__main__":
    main()

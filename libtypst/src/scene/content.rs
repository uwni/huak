//! A fixed-size drawing as a Typst value. Placement and scaling belong to
//! the surrounding content. Clones share the frame's immutable item storage.
use super::Scene;
use typst_core::diag::{bail, SourceResult};
use typst_core::engine::Engine;
use typst_core::foundations::{elem, Args, Construct, Content, NativeElement, Packed};
use typst_core::layout::{BlockElem, Frame};

/// The private capture for a block layout callback.
#[elem(Construct)]
struct SceneElem {
    #[required]
    #[internal]
    frame: Frame,
}

impl Construct for SceneElem {
    fn construct(_: &mut Engine, args: &mut Args) -> SourceResult<Content> {
        bail!(args.span, "a scene must be supplied by the host")
    }
}

impl Scene {
    pub(crate) fn content(&self) -> Content {
        let scene = Packed::new(SceneElem::new(self.frame.clone()));
        BlockElem::single_layouter(scene, |scene, _, _, _, _| Ok(scene.frame.clone())).pack()
    }
}

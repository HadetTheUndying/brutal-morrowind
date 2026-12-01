#ifndef OPENMW_MWRENDER_ROTATECONTROLLER_H
#define OPENMW_MWRENDER_ROTATECONTROLLER_H

#include <components/sceneutil/nodecallback.hpp>
#include <osg/Quat>
#include <osg/Vec3f>
#include <osg/observer_ptr>

#include <functional>

namespace osg
{
    class MatrixTransform;
}

namespace MWRender
{

    /// Applies a rotation in \a relativeTo's space.
    /// @note Assumes that the node being rotated has its "original" orientation set every frame by a different
    /// controller. The rotation is then applied on top of that orientation.
    class RotateController : public SceneUtil::NodeCallback<RotateController, osg::MatrixTransform*>
    {
    public:
        RotateController(osg::Node* relativeTo);

        void setEnabled(bool enabled);
        void setOffset(const osg::Vec3f& offset);
        void setRotate(const osg::Quat& rotate);
        void setRotationPivot(const osg::Vec3f& pivot)
        {
            mRotationPivot = pivot;
            mUseRotationPivot = true;
        }

        void setPivotTarget(const osg::Node* target, float blend)
        {
            mPivotTarget = target;
            mPivotTargetBlend = blend;
        }

        void setRotationCarrier(const osg::MatrixTransform* carrier) { mRotationCarrier = carrier; }

        /// Dynamic pivot in relativeTo space, evaluated during update traversal.
        void setPivotProvider(std::function<osg::Vec3f()> provider)
        {
            mPivotProvider = std::move(provider);
            mUseRotationPivot = true;
        }

        /// An extra offset evaluated during the update traversal, after nodes traversed earlier are posed.
        void setOffsetProvider(std::function<osg::Vec3f()> provider) { mOffsetProvider = std::move(provider); }

        /// Post-rotation and post-offset world-space position of the pivot applied on the latest update traversal.
        const osg::Vec3f& getLastPostPivot() const { return mLastPostPivot; }

        const osg::Vec3f& getOffset() const { return mOffset; }

        const osg::Quat& getRotate() const { return mRotate; }

        osg::Node* getRelativeTo() const { return mRelativeTo; }

        void operator()(osg::MatrixTransform* node, osg::NodeVisitor* nv);

    protected:
        bool mEnabled;
        osg::Vec3f mOffset;
        osg::Vec3f mRotationPivot;
        osg::Vec3f mLastPostPivot;
        bool mUseRotationPivot = false;
        osg::observer_ptr<const osg::Node> mPivotTarget;
        float mPivotTargetBlend = 0.f;
        const osg::MatrixTransform* mRotationCarrier = nullptr;
        std::function<osg::Vec3f()> mPivotProvider;
        std::function<osg::Vec3f()> mOffsetProvider;
        osg::Quat mRotate;
        osg::Node* mRelativeTo;
    };

}

#endif

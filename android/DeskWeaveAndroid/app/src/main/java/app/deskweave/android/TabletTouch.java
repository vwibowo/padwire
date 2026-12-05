package app.deskweave.android;

import android.view.MotionEvent;
import android.view.SurfaceView;
import android.view.View;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;

final class TabletTouch implements View.OnTouchListener, View.OnGenericMotionListener {
    interface Sender { void send(int type, byte[] payload); }

    private final SurfaceView view;
    private final Sender sender;
    private int videoWidth;
    private int videoHeight;
    private boolean pressed;
    private boolean pendingDown;
    private boolean multiTouch;
    private boolean multiMoved;
    private float firstX;
    private float firstY;
    private float lastX;
    private float lastY;
    private float lastDistance;
    private float lastAngle;
    private int maxPointers;
    private final Runnable delayedDown = () -> {
        if (pendingDown) {
            pendingDown = false;
            pressed = true;
            sendTouch(0, 0, 0, firstX, firstY, 1, 0, 0);
        }
    };

    TabletTouch(SurfaceView view, Sender sender) {
        this.view = view;
        this.sender = sender;
        view.setOnTouchListener(this);
        view.setOnGenericMotionListener(this);
    }

    void setVideoSize(int width, int height) {
        videoWidth = width;
        videoHeight = height;
    }

    void reset() {
        view.removeCallbacks(delayedDown);
        pendingDown = false;
        if (pressed) sendTouch(2, 0, 0, lastX, lastY, 0, 0, 0);
        pressed = false;
        multiTouch = false;
    }

    @Override
    public boolean onTouch(View ignored, MotionEvent event) {
        if (videoWidth == 0 || videoHeight == 0) return true;
        int action = event.getActionMasked();
        int count = event.getPointerCount();
        int index = event.getActionIndex();
        int tool = event.getToolType(index);
        boolean stylus = tool == MotionEvent.TOOL_TYPE_STYLUS
                || tool == MotionEvent.TOOL_TYPE_ERASER;
        if (stylus && count == 1) return stylusEvent(event, action, index);

        switch (action) {
            case MotionEvent.ACTION_DOWN:
                reset();
                firstX = lastX = event.getX(0);
                firstY = lastY = event.getY(0);
                maxPointers = 1;
                pendingDown = true;
                view.postDelayed(delayedDown, 45);
                return true;
            case MotionEvent.ACTION_POINTER_DOWN:
                maxPointers = Math.max(maxPointers, count);
                if (pendingDown) {
                    view.removeCallbacks(delayedDown);
                    pendingDown = false;
                }
                if (pressed) {
                    sendTouch(2, 0, 0, lastX, lastY, 0, 0, 0);
                    pressed = false;
                }
                multiTouch = true;
                multiMoved = false;
                lastX = centroidX(event);
                lastY = centroidY(event);
                sendTouch(4, 0, 0, lastX, lastY, 0, 0, 0);
                if (count >= 2) {
                    lastDistance = distance(event);
                    lastAngle = angle(event);
                }
                firstX = lastX;
                firstY = lastY;
                return true;
            case MotionEvent.ACTION_MOVE:
                if (multiTouch) {
                    float x = centroidX(event);
                    float y = centroidY(event);
                    float dx = x - lastX;
                    float dy = y - lastY;
                    if (count == 2) {
                        float distance = distance(event);
                        float angle = angle(event);
                        float zoom = lastDistance > 0 ? distance / lastDistance - 1 : 0;
                        float rotation = (float) Math.toDegrees(angle - lastAngle);
                        if (rotation > 180) rotation -= 360;
                        if (rotation < -180) rotation += 360;
                        if (Math.abs(zoom) > 0.012f) {
                            sendGesture(2, 0, Math.round(zoom * 1000));
                            multiMoved = true;
                        } else if (Math.abs(rotation) > 2.5f) {
                            sendGesture(3, 0, Math.round(rotation * 100));
                            multiMoved = true;
                        } else if (Math.abs(dx) + Math.abs(dy) > 1) {
                            sendGesture(1, Math.round(dx), Math.round(dy));
                            if (Math.abs(x - firstX) + Math.abs(y - firstY) > 16) {
                                multiMoved = true;
                            }
                        }
                        lastDistance = distance;
                        lastAngle = angle;
                    }
                    lastX = x;
                    lastY = y;
                    return true;
                }
                lastX = event.getX(0);
                lastY = event.getY(0);
                if (pendingDown && Math.hypot(lastX - firstX, lastY - firstY) > 8) {
                    view.removeCallbacks(delayedDown);
                    delayedDown.run();
                }
                if (pressed) sendTouch(1, 0, 0, lastX, lastY, 1, 0, 0);
                return true;
            case MotionEvent.ACTION_POINTER_UP:
                if (multiTouch && count == 2 && !multiMoved) sendGesture(5, 0, 0);
                return true;
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_CANCEL:
                if (multiTouch && maxPointers >= 3 &&
                        Math.abs(lastX - firstX) > 80 &&
                        Math.abs(lastX - firstX) > Math.abs(lastY - firstY)) {
                    sendGesture(4, lastX > firstX ? 100 : -100, 0);
                } else if (pendingDown) {
                    view.removeCallbacks(delayedDown);
                    delayedDown.run();
                }
                if (pressed) sendTouch(2, 0, 0, event.getX(0), event.getY(0), 0, 0, 0);
                pressed = false;
                pendingDown = false;
                multiTouch = false;
                return true;
            default: return true;
        }
    }

    @Override
    public boolean onGenericMotion(View ignored, MotionEvent event) {
        if (event.getActionMasked() != MotionEvent.ACTION_HOVER_MOVE ||
                event.getToolType(0) != MotionEvent.TOOL_TYPE_STYLUS) return false;
        sendStylus(4, event, 0);
        return true;
    }

    private boolean stylusEvent(MotionEvent event, int action, int index) {
        switch (action) {
            case MotionEvent.ACTION_DOWN:
                reset();
                pressed = true;
                sendStylus(0, event, index);
                return true;
            case MotionEvent.ACTION_MOVE:
                sendStylus(1, event, index);
                return true;
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_CANCEL:
                sendStylus(2, event, index);
                pressed = false;
                return true;
            default: return true;
        }
    }

    private void sendStylus(int phase, MotionEvent event, int index) {
        float tilt = event.getAxisValue(MotionEvent.AXIS_TILT, index);
        float orientation = event.getOrientation(index);
        float xTilt = (float) (Math.sin(tilt) * Math.sin(orientation));
        float yTilt = (float) (Math.sin(tilt) * Math.cos(orientation));
        int button = event.getToolType(index) == MotionEvent.TOOL_TYPE_ERASER ||
                (event.getButtonState() & MotionEvent.BUTTON_STYLUS_PRIMARY) != 0 ? 1 : 0;
        sendTouch(phase, 1, button, event.getX(index), event.getY(index),
                event.getPressure(index), xTilt, yTilt);
    }

    private void sendTouch(int phase, int tool, int button, float x, float y,
                           float pressure, float tiltX, float tiltY) {
        float scale = Math.min(view.getWidth() / (float) videoWidth,
                view.getHeight() / (float) videoHeight);
        float left = (view.getWidth() - videoWidth * scale) / 2;
        float top = (view.getHeight() - videoHeight * scale) / 2;
        float nx = (x - left) / (videoWidth * scale);
        float ny = (y - top) / (videoHeight * scale);
        if (!Float.isFinite(nx) || !Float.isFinite(ny)) return;
        if ((nx < 0 || nx > 1 || ny < 0 || ny > 1) && phase == 0) return;
        ByteBuffer packet = ByteBuffer.allocate(16).order(ByteOrder.BIG_ENDIAN);
        packet.put((byte) phase).put((byte) tool).put((byte) button).put((byte) 0);
        packet.putShort((short) Math.round(clamp(nx) * 65535));
        packet.putShort((short) Math.round(clamp(ny) * 65535));
        packet.putShort((short) Math.round(clamp(pressure) * 65535));
        packet.putShort((short) Math.round(Math.max(-1, Math.min(1, tiltX)) * 32767));
        packet.putShort((short) Math.round(Math.max(-1, Math.min(1, tiltY)) * 32767));
        packet.putShort((short) 0);
        sender.send(2, packet.array());
    }

    private void sendGesture(int kind, int dx, int dy) {
        ByteBuffer packet = ByteBuffer.allocate(8).order(ByteOrder.BIG_ENDIAN);
        packet.put((byte) kind).put((byte) 0);
        packet.putShort((short) Math.max(Short.MIN_VALUE, Math.min(Short.MAX_VALUE, dx)));
        packet.putShort((short) Math.max(Short.MIN_VALUE, Math.min(Short.MAX_VALUE, dy)));
        packet.putShort((short) 0);
        sender.send(3, packet.array());
    }

    private static float clamp(float value) { return Math.max(0, Math.min(1, value)); }
    private static float centroidX(MotionEvent event) {
        float sum = 0;
        for (int i = 0; i < event.getPointerCount(); i++) sum += event.getX(i);
        return sum / event.getPointerCount();
    }
    private static float centroidY(MotionEvent event) {
        float sum = 0;
        for (int i = 0; i < event.getPointerCount(); i++) sum += event.getY(i);
        return sum / event.getPointerCount();
    }
    private static float distance(MotionEvent event) {
        return (float) Math.hypot(event.getX(1) - event.getX(0),
                event.getY(1) - event.getY(0));
    }
    private static float angle(MotionEvent event) {
        return (float) Math.atan2(event.getY(1) - event.getY(0),
                event.getX(1) - event.getX(0));
    }
}

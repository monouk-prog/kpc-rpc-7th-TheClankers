FROM koniot/clankers:melodic-v2

USER root

# 1. Pre-create mount parents, catkin workspace structure, and runtime directory.
# Setting ownership to clankers (1000:1000) prevents Docker runtime bind mounts
# from auto-creating missing parents as root:root.
# Pre-creating the symlink ensures container exec / postCreateCommand can chdir
# into /home/clankers/catkin_ws without "no such file or directory" errors.
RUN mkdir -p /home/clankers/kibo_melodic_ws/catkin_ws/src /tmp/runtime-clankers \
    && ln -sfn /home/clankers/kibo_melodic_ws/catkin_ws /home/clankers/catkin_ws \
    && chown -R 1000:1000 /home/clankers /tmp/runtime-clankers \
    && chmod 700 /tmp/runtime-clankers

# 2. Consolidate ROS Melodic & underlay environment setup in ~/.bashrc (without duplicates)
RUN if ! grep -qxF 'source /opt/ros/melodic/setup.bash' /home/clankers/.bashrc; then \
        echo 'source /opt/ros/melodic/setup.bash' >> /home/clankers/.bashrc; \
    fi \
    && sed -i '/catkin_ws/d' /home/clankers/.bashrc \
    && sed -i '/intball2_ws/d' /home/clankers/.bashrc \
    && sed -i '/ros_python3_ws/d' /home/clankers/.bashrc

RUN cat <<'EOF' >> /home/clankers/.bashrc
if [ -f /opt/ros_python3_ws/devel/setup.bash ]; then
  source /opt/ros_python3_ws/devel/setup.bash
elif [ -f /opt/intball2_ws/Int-Ball2_platform_simulator/devel/setup.bash ]; then
  source /opt/intball2_ws/Int-Ball2_platform_simulator/devel/setup.bash
fi

if [ -f /home/clankers/catkin_ws/devel/setup.bash ]; then
  source /home/clankers/catkin_ws/devel/setup.bash --extend
fi
EOF

RUN chown 1000:1000 /home/clankers/.bashrc

# TurtleBot3 model (original Melodic v2 default)
ENV TURTLEBOT3_MODEL=waffle

# Make the Int-Ball2 packages visible even before an interactive shell sources
# a Catkin setup file. The overlay setup files add the same paths explicitly.
ENV ROS_PACKAGE_PATH=/opt/ros_python3_ws/src:/opt/intball2_ws/Int-Ball2_platform_simulator/src:/opt/ros/melodic/share

# 3. Allow passwordless sudo for clankers so the /opt/vscode-glibc/patchelf wrapper
# can fix ownership on root-owned files in /vscode during VS Code Server updates.
RUN mkdir -p /etc/sudoers.d \
    && echo 'clankers ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/clankers \
    && chmod 0440 /etc/sudoers.d/clankers

# Ensure clankers UID/GID remains 1000:1000
USER clankers
WORKDIR /home/clankers/catkin_ws
